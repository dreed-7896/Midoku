#![no_std]

use aidoku::{
	alloc::{format, string::{String, ToString}, vec::Vec},
	helpers::uri::encode_uri_component,
	imports::{
		defaults::{defaults_get, defaults_set, DefaultValue},
		net::{set_rate_limit, Request, TimeUnit},
	},
	prelude::*,
	Chapter, ContentRating, DeepLinkHandler, DeepLinkResult, FilterValue, Home, HomeLayout,
	ImageRequestProvider, Listing, ListingProvider, Manga, MangaPageResult, MangaStatus, Page,
	PageContent, Result, Source, UpdateStrategy, Viewer,
};
use serde::Deserialize;
use serde_json::{json, Value};

const BASE_URL: &str = "https://hiperdex.tv";
const API_HEADER: &str = "yceqt7qgu004";
/// Session cookie the API requires; kept here so requests work without a cookie jar.
const COOKIE_KEY: &str = "session_cookie";

#[derive(Deserialize)]
struct SearchContent {
	#[serde(default)]
	hits: Vec<MangaDto>,
}

#[derive(Deserialize)]
struct MangaDto {
	id: i64,
	slug: String,
	title: String,
	synopsis: Option<String>,
	#[serde(rename = "coverUrl")]
	cover_url: Option<String>,
	status: Option<String>,
	// The API sends null as well as omitting these.
	#[serde(default)]
	genres: Option<Vec<String>>,
	#[serde(default)]
	authors: Option<Vec<String>>,
	#[serde(default)]
	artists: Option<Vec<String>>,
	#[serde(rename = "type")]
	manga_type: Option<String>,
	#[serde(rename = "contentRating")]
	content_rating: Option<String>,
}

#[derive(Deserialize)]
struct ChapterDto {
	id: i64,
	number: f32,
	title: Option<String>,
	#[serde(rename = "createdAt")]
	created_at: Option<String>,
}

#[derive(Deserialize)]
struct PageDto {
	#[serde(rename = "pageOrder")]
	page_order: i32,
	#[serde(rename = "webpUrl")]
	webp_url: String,
	#[serde(rename = "avifUrl")]
	avif_url: Option<String>,
}

struct HiperDex;

/// `name=value` pairs from a (possibly combined) Set-Cookie header.
fn cookie_pairs(set_cookie: &str) -> String {
	const ATTRIBUTES: [&str; 7] = ["expires", "max-age", "path", "domain", "samesite", "secure", "httponly"];
	let mut pairs: Vec<&str> = Vec::new();
	for part in set_cookie.split([',', '\n']) {
		let pair = part.split(';').next().unwrap_or_default().trim();
		let Some((name, value)) = pair.split_once('=') else { continue };
		let name = name.trim();
		if name.is_empty() || value.trim().is_empty() || name.contains(' ')
			|| ATTRIBUTES.iter().any(|attribute| name.eq_ignore_ascii_case(attribute))
		{
			continue;
		}
		pairs.push(pair);
	}
	pairs.join("; ")
}

/// Unix seconds for an ISO-8601 UTC timestamp such as `2026-02-28T05:10:08.000Z`.
fn parse_iso_date(value: &str) -> Option<i64> {
	let bytes = value.as_bytes();
	if bytes.len() < 19 {
		return None;
	}
	let number = |range: core::ops::Range<usize>| -> Option<i64> { value.get(range)?.parse().ok() };
	let (year, month, day) = (number(0..4)?, number(5..7)?, number(8..10)?);
	let (hour, minute, second) = (number(11..13)?, number(14..16)?, number(17..19)?);
	if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
		return None;
	}
	// Days from civil (Howard Hinnant).
	let y = if month <= 2 { year - 1 } else { year };
	let era = if y >= 0 { y } else { y - 399 } / 400;
	let yoe = y - era * 400;
	let mp = (month + 9) % 12;
	let doy = (153 * mp + 2) / 5 + day - 1;
	let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
	let days = era * 146_097 + doe - 719_468;
	Some(days * 86_400 + hour * 3_600 + minute * 60 + second)
}

impl HiperDex {
	fn api_request(url: &str) -> Result<Request> {
		let mut request = Request::get(url)?
			.header("x-cfg-auth", API_HEADER)
			.header("Accept", "application/json")
			.header("Referer", &format!("{BASE_URL}/"));
		if let Some(cookie) = defaults_get::<String>(COOKIE_KEY).filter(|value| !value.is_empty()) {
			request = request.header("Cookie", &cookie);
		}
		Ok(request)
	}

	/// The site issues the API session cookie with its HTML pages.
	fn refresh_session() -> Result<()> {
		let response = Request::get(format!("{BASE_URL}/"))?
			.header("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8")
			.send()?;
		if let Some(set_cookie) = response.get_header("Set-Cookie") {
			let pairs = cookie_pairs(&set_cookie);
			if !pairs.is_empty() {
				defaults_set(COOKIE_KEY, DefaultValue::String(pairs));
			}
		}
		Ok(())
	}

	fn request_json(url: &str) -> Result<Value> {
		let mut response = Self::api_request(url)?.send()?;
		if matches!(response.status_code(), 401 | 403) {
			drop(response);
			Self::refresh_session()?;
			response = Self::api_request(url)?.send()?;
		}
		match response.status_code() {
			200..=299 => {}
			401 | 403 => bail!("HiperDex refused the request. Open the site in the browser once, then retry."),
			429 => bail!("HiperDex is rate limiting requests. Try again in a minute."),
			status => bail!("HiperDex returned HTTP {status}."),
		}
		response
			.get_json_owned()
			.map_err(|_| aidoku::AidokuError::message("HiperDex returned an unreadable response."))
	}

	fn endpoint(path: &str, input: Value) -> String {
		format!(
			"{BASE_URL}/api/trpc/{path}?input={}",
			encode_uri_component(json!({ "json": input }).to_string())
		)
	}

	fn result_json(value: &Value) -> Option<&Value> {
		value.get("result")?.get("data")?.get("json")
	}

	fn manga_from_dto(dto: MangaDto) -> Option<Manga> {
		let mut tags = dto.genres.unwrap_or_default();
		if let Some(kind) = dto.manga_type.as_ref() {
			tags.push(kind.clone());
		}
		if let Some(rating) = dto.content_rating.as_ref() {
			tags.push(rating.clone());
		}
		let status = match dto.status.as_deref().map(|value| value.to_ascii_lowercase()).as_deref() {
			Some("ongoing") => MangaStatus::Ongoing,
			Some("completed") => MangaStatus::Completed,
			Some("hiatus") => MangaStatus::Hiatus,
			Some("cancelled") | Some("canceled") => MangaStatus::Cancelled,
			_ => MangaStatus::Unknown,
		};
		let viewer = match dto.manga_type.as_deref().map(|value| value.to_ascii_lowercase()).as_deref() {
			Some("manhwa") | Some("manhua") | Some("webtoon") => Viewer::Webtoon,
			_ => Viewer::RightToLeft,
		};
		Some(Manga {
			key: format!("{}#{}", dto.slug, dto.id),
			title: dto.title,
			cover: dto.cover_url,
			artists: dto.artists.filter(|values| !values.is_empty()),
			authors: dto.authors.filter(|values| !values.is_empty()),
			description: dto.synopsis,
			url: Some(format!("{BASE_URL}/manga/{}", dto.slug)),
			tags: (!tags.is_empty()).then_some(tags),
			status,
			content_rating: ContentRating::NSFW,
			viewer,
			update_strategy: UpdateStrategy::Always,
			..Default::default()
		})
	}

	fn search(query: &str, sort: &str, page: i32) -> Result<MangaPageResult> {
		let input = json!({
			"q": query,
			"sort": sort,
			"filters": {},
			"limit": 30,
			"offset": (page - 1) * 30,
			"maxRating": "pornographic"
		});
		let value = Self::request_json(&Self::endpoint("search.query", input))?;
		let data = Self::result_json(&value)
			.ok_or_else(|| aidoku::AidokuError::message("Invalid search response"))?;
		let wrapper: SearchContent = serde_json::from_value(data.clone())
			.map_err(|_| aidoku::AidokuError::message("Invalid search response"))?;
		let has_next_page = wrapper.hits.len() >= 30;
		Ok(MangaPageResult {
			entries: wrapper
				.hits
				.into_iter()
				.filter_map(Self::manga_from_dto)
				.collect(),
			has_next_page,
		})
	}

	fn slug(key: &str) -> &str {
		key.split('#').next().unwrap_or(key).trim_matches('/')
	}

	fn id(key: &str) -> Option<i64> {
		key.split('#').nth(1)?.parse().ok()
	}

	fn details(slug: &str) -> Result<Manga> {
		let value = Self::request_json(&Self::endpoint(
			"series.bySlugWithGenres",
			json!({ "slug": slug }),
		))?;
		let data = Self::result_json(&value)
			.filter(|data| !data.is_null())
			.ok_or_else(|| aidoku::AidokuError::message("This title is no longer on HiperDex."))?;
		let dto: MangaDto = serde_json::from_value(data.clone())
			.map_err(|_| aidoku::AidokuError::message("Invalid title response"))?;
		Self::manga_from_dto(dto)
			.ok_or_else(|| aidoku::AidokuError::message("This title is not supported."))
	}

	fn chapter_label(number: f32) -> String {
		let mut label = number.to_string();
		if label.ends_with(".0") {
			label.truncate(label.len() - 2);
		}
		label
	}

	fn chapters(series_id: i64, slug: &str) -> Result<Vec<Chapter>> {
		// The single-procedure call returns every chapter; the batched one is paged.
		let value = Self::request_json(&Self::endpoint(
			"series.chapters",
			json!({ "seriesId": series_id }),
		))?;
		let data = Self::result_json(&value)
			.ok_or_else(|| aidoku::AidokuError::message("Invalid chapter response"))?;
		let chapters: Vec<ChapterDto> = serde_json::from_value(data.clone())
			.map_err(|_| aidoku::AidokuError::message("Invalid chapter response"))?;
		Ok(chapters
			.into_iter()
			.map(|chapter| {
				let label = Self::chapter_label(chapter.number);
				Chapter {
					key: format!("{slug}#{}#{}", chapter.number, chapter.id),
					title: chapter.title.filter(|title| !title.trim().is_empty()),
					chapter_number: Some(chapter.number),
					date_uploaded: chapter.created_at.as_deref().and_then(parse_iso_date),
					url: Some(format!("{BASE_URL}/manga/{slug}/{label}")),
					language: Some("en".into()),
					..Default::default()
				}
			})
			.collect())
	}

	fn pages(slug: &str, chapter_number: f32, chapter_id: Option<i64>) -> Result<Vec<Page>> {
		let mut input = json!({ "seriesSlug": slug, "chapterNumber": chapter_number });
		if let Some(id) = chapter_id {
			input["chapterId"] = json!(id);
		}
		let value = Self::request_json(&Self::endpoint("reader.chapterPages", input))?;
		let mut pages: Vec<PageDto> = Self::result_json(&value)
			.and_then(|data| serde_json::from_value(data.clone()).ok())
			.unwrap_or_default();
		pages.sort_by_key(|page| page.page_order);
		Ok(pages
			.into_iter()
			.map(|page| Page {
				content: PageContent::url(page.avif_url.filter(|url| !url.is_empty()).unwrap_or(page.webp_url)),
				..Default::default()
			})
			.collect())
	}
}

impl Source for HiperDex {
	fn new() -> Self {
		// Same pace as Keiyoushi's client; the API throttles bursts.
		set_rate_limit(3, 1, TimeUnit::Seconds);
		Self
	}

	fn get_search_manga_list(
		&self,
		query: Option<String>,
		page: i32,
		_filters: Vec<FilterValue>,
	) -> Result<MangaPageResult> {
		Self::search(query.as_deref().unwrap_or(""), "relevance", page)
	}

	fn get_manga_update(
		&self,
		manga: Manga,
		needs_details: bool,
		needs_chapters: bool,
	) -> Result<Manga> {
		let slug = Self::slug(&manga.key).to_string();
		let mut updated = if needs_details || Self::id(&manga.key).is_none() {
			Self::details(&slug)?
		} else {
			manga
		};
		let series_id = Self::id(&updated.key)
			.ok_or_else(|| aidoku::AidokuError::message("Missing series ID"))?;
		if needs_chapters {
			updated.chapters = Some(Self::chapters(series_id, &slug)?);
		}
		Ok(updated)
	}

	fn get_page_list(&self, _manga: Manga, chapter: Chapter) -> Result<Vec<Page>> {
		let mut parts = chapter.key.split('#');
		let slug = parts.next().unwrap_or_default().to_string();
		let chapter_number = parts
			.next()
			.and_then(|value| value.parse::<f32>().ok())
			.or(chapter.chapter_number)
			.unwrap_or(1.0);
		let chapter_id = parts.next().and_then(|value| value.parse::<i64>().ok());
		let mut pages = Self::pages(&slug, chapter_number, chapter_id)?;
		if pages.is_empty() {
			// An expired session can return an empty list instead of 401.
			Self::refresh_session()?;
			pages = Self::pages(&slug, chapter_number, chapter_id)?;
		}
		if pages.is_empty() {
			bail!("HiperDex returned no pages for this chapter.");
		}
		Ok(pages)
	}
}

impl ListingProvider for HiperDex {
	fn get_manga_list(&self, listing: Listing, page: i32) -> Result<MangaPageResult> {
		match listing.id.as_str() {
			"popular" => Self::search("", "popular", page),
			"latest" => Self::search("", "recent", page),
			_ => bail!("Unknown listing"),
		}
	}
}

impl Home for HiperDex {
	fn get_home(&self) -> Result<HomeLayout> {
		Ok(midoku_madara::home_layout(
			Self::search("", "popular", 1)?.entries,
			Self::search("", "recent", 1)?.entries,
		))
	}
}

impl ImageRequestProvider for HiperDex {
	fn get_image_request(
		&self,
		url: String,
		_context: Option<aidoku::PageContext>,
	) -> Result<Request> {
		Ok(Request::get(url)?.header("Referer", BASE_URL))
	}
}

impl DeepLinkHandler for HiperDex {
	fn handle_deep_link(&self, url: String) -> Result<Option<DeepLinkResult>> {
		let Some(path) = url.strip_prefix(&format!("{BASE_URL}/manga/")) else {
			return Ok(None);
		};
		let slug = path.trim_matches('/').split('/').next().unwrap_or_default();
		Ok((!slug.is_empty()).then_some(DeepLinkResult::Manga { key: slug.into() }))
	}
}

register_source!(
	HiperDex,
	ListingProvider,
	Home,
	ImageRequestProvider,
	DeepLinkHandler
);
