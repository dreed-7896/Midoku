#![no_std]

use aidoku::{
	alloc::{borrow::ToOwned, format, string::{String, ToString}, vec::Vec},
	helpers::uri::QueryParameters,
	imports::{
		html::Document,
		net::{set_rate_limit, Request, TimeUnit},
	},
	prelude::*,
	Chapter, ContentRating, DeepLinkHandler, DeepLinkResult, FilterValue, Home, HomeLayout,
	ImageRequestProvider, Listing, ListingProvider, Manga, MangaPageResult, MangaStatus, Page,
	PageContent, Result, Source, UpdateStrategy,
};
use serde_json::Value;

const BASE_URL: &str = "https://hentai2read.com";

/// First path segments that are listings rather than books.
const LISTING_PATHS: [&str; 10] = [
	"browse", "search", "ranking", "tags", "category", "content", "artist", "parody", "character",
	"language",
];

struct Hentai2Read;

fn absolute_url(value: &str) -> String {
	let value = value.trim();
	if value.starts_with("http://") || value.starts_with("https://") {
		value.into()
	} else if let Some(rest) = value.strip_prefix("//") {
		format!("https://{rest}")
	} else if value.starts_with('/') {
		format!("{BASE_URL}{value}")
	} else {
		format!("{BASE_URL}/{value}")
	}
}

fn path_key(value: &str) -> String {
	let url = absolute_url(value);
	url.strip_prefix(BASE_URL).filter(|path| !path.is_empty()).unwrap_or("/").to_owned()
}

fn string(value: &Value) -> Option<String> {
	value.as_str().map(str::trim).filter(|text| !text.is_empty()).map(Into::into)
}

fn push_name(names: &mut Vec<String>, tag: &Value) {
	if let Some(name) = string(&tag["name"]) {
		if name != "Unknown" && !names.contains(&name) {
			names.push(name);
		}
	}
}

fn names(values: &Value) -> Vec<String> {
	let mut names: Vec<String> = Vec::new();
	for tag in values.as_array().into_iter().flatten() {
		push_name(&mut names, tag);
	}
	names
}

fn non_empty(values: Vec<String>) -> Option<Vec<String>> {
	(!values.is_empty()).then_some(values)
}

/// "Dec 8, 2026" as a UTC timestamp.
fn parse_date(value: &str) -> Option<i64> {
	const MONTHS: [&str; 12] = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];
	let mut parts = value.split(|ch: char| ch.is_whitespace() || ch == ',').filter(|part| !part.is_empty());
	let month_name = parts.next()?.to_ascii_lowercase();
	let month = MONTHS.iter().position(|name| month_name.starts_with(name))? as i64 + 1;
	let day: i64 = parts.next()?.trim_end_matches(|ch: char| ch.is_ascii_alphabetic()).parse().ok()?;
	let year: i64 = parts.next()?.parse().ok()?;
	let year = if month <= 2 { year - 1 } else { year };
	let era = year.div_euclid(400);
	let yoe = year - era * 400;
	let doy = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
	let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
	Some((era * 146_097 + doe - 719_468) * 86_400)
}

impl Hentai2Read {
	/// The site is an Inertia app: every page carries its data as JSON.
	fn page_data(document: &Document) -> Result<Value> {
		let json = document
			.select_first("script[data-page=app]")
			.and_then(|script| script.data().filter(|data| !data.trim().is_empty()).or_else(|| script.html()))
			.or_else(|| document.select_first("#app[data-page]").and_then(|app| app.attr("data-page")))
			.ok_or_else(|| error!("Page data not found. Open the site in the web view to pass the browser check."))?;
		serde_json::from_str(&json).map_err(|_| error!("Invalid page data"))
	}

	fn fetch_data(url: &str) -> Result<Value> {
		Self::page_data(&Request::get(url)?.header("Referer", BASE_URL).html()?)
	}

	fn listing(url: &str) -> Result<MangaPageResult> {
		let data = Self::fetch_data(url)?;
		let props = &data["props"];
		let mut entries: Vec<Manga> = Vec::new();
		// Rankings list `podium` (top three, page 1 only) and `grid` instead of `books`.
		for list in [&props["books"]["data"], &props["podium"], &props["grid"]] {
			for book in list.as_array().into_iter().flatten() {
				let (Some(title), Some(url)) = (string(&book["title"]), string(&book["url"])) else {
					continue;
				};
				let key = path_key(&url);
				if entries.iter().any(|manga| manga.key == key) {
					continue;
				}
				let mut artist = Vec::new();
				push_name(&mut artist, &book["artist"]);
				let artists = non_empty(artist);
				entries.push(Manga {
					key,
					title,
					cover: string(&book["cover"]).map(|cover| absolute_url(&cover)),
					authors: artists.clone(),
					artists,
					url: Some(absolute_url(&url)),
					content_rating: ContentRating::NSFW,
					..Default::default()
				});
			}
		}
		let pages = if props["books"].is_object() { &props["books"] } else { &props["pages"] };
		let has_next_page = match (pages["page"].as_i64(), pages["lastPage"].as_i64()) {
			(Some(page), Some(last)) => page < last,
			_ => false,
		};
		Ok(MangaPageResult { entries, has_next_page })
	}

	fn popular(page: i32) -> Result<MangaPageResult> {
		let mut query = QueryParameters::new();
		query.push("period", Some("week"));
		if page > 1 {
			query.push("page", Some(&page.to_string()));
		}
		Self::listing(&format!("{BASE_URL}/ranking?{query}"))
	}

	/// `/browse` pages with a `/page-N` segment.
	fn latest(page: i32) -> Result<MangaPageResult> {
		if page > 1 {
			Self::listing(&format!("{BASE_URL}/browse/page-{page}"))
		} else {
			Self::listing(&format!("{BASE_URL}/browse"))
		}
	}

	fn chapter(value: &Value) -> Option<Chapter> {
		let url = absolute_url(&string(&value["url"])?);
		let number = string(&value["number"]);
		let locked = value["isMembers"].as_bool().unwrap_or(false);
		let title = string(&value["title"]);
		let title = match (title, locked) {
			(Some(title), true) => Some(format!("🔒 {title}")),
			(None, true) => Some("🔒 Members only".into()),
			(title, false) => title,
		};
		Some(Chapter {
			key: url.clone(),
			title,
			chapter_number: number.and_then(|number| number.parse().ok()),
			date_uploaded: string(&value["date"]).and_then(|date| parse_date(&date)),
			url: Some(url),
			language: Some("en".into()),
			locked,
			..Default::default()
		})
	}
}

impl Source for Hentai2Read {
	fn new() -> Self {
		set_rate_limit(2, 1, TimeUnit::Seconds);
		Self
	}

	fn get_search_manga_list(
		&self,
		query: Option<String>,
		page: i32,
		_filters: Vec<FilterValue>,
	) -> Result<MangaPageResult> {
		let Some(query) = query.filter(|query| !query.trim().is_empty()) else {
			return Self::latest(page);
		};
		let mut params = QueryParameters::new();
		params.push("q", Some(query.trim()));
		if page > 1 {
			params.push("page", Some(&page.to_string()));
		}
		Self::listing(&format!("{BASE_URL}/search?{params}"))
	}

	fn get_manga_update(
		&self,
		mut manga: Manga,
		needs_details: bool,
		needs_chapters: bool,
	) -> Result<Manga> {
		let url = absolute_url(&manga.key);
		let data = Self::fetch_data(&url)?;
		let props = &data["props"];
		let book = &props["book"];
		if !book.is_object() {
			bail!("Manga page not found. Migrate or re-add this entry.");
		}

		if needs_details {
			manga.title = string(&book["title"]).unwrap_or(manga.title);
			manga.cover = string(&book["cover"]).map(|cover| absolute_url(&cover)).or(manga.cover);
			let groups = book["groups"].as_array().map(Vec::as_slice).unwrap_or_default();
			let group = |kind: &str| -> Vec<String> {
				let mut values: Vec<String> = Vec::new();
				for group in groups.iter().filter(|group| group["type"].as_str() == Some(kind)) {
					for tag in group["tags"].as_array().into_iter().flatten() {
						push_name(&mut values, tag);
					}
				}
				values
			};
			let artists = non_empty(group("artist"));
			manga.authors = artists.clone();
			manga.artists = artists;
			manga.tags = non_empty(names(&book["tags"]));
			let status = string(&book["status"]["label"]).unwrap_or_default().to_ascii_lowercase();
			manga.status = if status.contains("ongoing") {
				MangaStatus::Ongoing
			} else if status.contains("completed") {
				MangaStatus::Completed
			} else {
				MangaStatus::Unknown
			};
			let mut description: Vec<String> = Vec::new();
			let mut section = |label: &str, value: Option<String>| {
				if let Some(value) = value.filter(|value| !value.is_empty()) {
					description.push(format!("{label}: {value}"));
				}
			};
			section("Alternative Title", string(&book["alt"]));
			section("Parody", Some(group("parody").join(", ")));
			section("Character", Some(group("character").join(", ")));
			section("Type", string(&book["type"]["label"]));
			section("Language", Some(group("language").join(", ")));
			section("Released", book["year"].as_i64().map(|year| year.to_string()));
			manga.description = (!description.is_empty()).then(|| description.join("\n"));
			manga.url = Some(url);
			manga.content_rating = ContentRating::NSFW;
			manga.update_strategy = UpdateStrategy::Always;
		}

		if needs_chapters {
			let mut chapters: Vec<Chapter> = props["chapters"]
				.as_array()
				.into_iter()
				.flatten()
				.filter_map(Self::chapter)
				.collect();
			// Chapters are listed newest first.
			if let (Some(first), Some(last)) = (
				chapters.first().and_then(|chapter| chapter.chapter_number),
				chapters.last().and_then(|chapter| chapter.chapter_number),
			) {
				if first < last {
					chapters.reverse();
				}
			}
			manga.chapters = Some(chapters);
		}
		Ok(manga)
	}

	fn get_page_list(&self, _manga: Manga, chapter: Chapter) -> Result<Vec<Page>> {
		// Pre-redesign chapter links (/slug/N/) don't redirect to the new reader.
		if !chapter.key.contains("/reader/") {
			bail!("Outdated chapter link. Refresh the chapter list.");
		}
		let data = Self::fetch_data(&absolute_url(&chapter.key))?;
		let props = &data["props"];
		let images = props["images"].as_array().map(Vec::as_slice).unwrap_or_default();
		let avif = props["avif"].as_array().map(Vec::as_slice).unwrap_or_default();
		// `avif` holds the same pages by index; either fills a page missing from the other.
		let pages = (0..images.len().max(avif.len()))
			.filter_map(|index| images.get(index).and_then(string).or_else(|| avif.get(index).and_then(string)))
			.map(|url| Page { content: PageContent::url(absolute_url(&url)), ..Default::default() })
			.collect::<Vec<_>>();
		if pages.is_empty() {
			bail!("No readable pages were returned. Members-only chapters need a site login.");
		}
		Ok(pages)
	}
}

impl ListingProvider for Hentai2Read {
	fn get_manga_list(&self, listing: Listing, page: i32) -> Result<MangaPageResult> {
		match listing.id.as_str() {
			"popular" => Self::popular(page),
			"latest" => Self::latest(page),
			_ => bail!("Unknown listing"),
		}
	}
}

impl Home for Hentai2Read {
	fn get_home(&self) -> Result<HomeLayout> {
		Ok(midoku_madara::home_layout(Self::popular(1)?.entries, Self::latest(1)?.entries))
	}
}

impl ImageRequestProvider for Hentai2Read {
	fn get_image_request(&self, url: String, _context: Option<aidoku::PageContext>) -> Result<Request> {
		Ok(Request::get(url)?.header("Referer", &format!("{BASE_URL}/")))
	}
}

impl DeepLinkHandler for Hentai2Read {
	fn handle_deep_link(&self, url: String) -> Result<Option<DeepLinkResult>> {
		let url = url.replacen("http://", "https://", 1).replacen("://www.", "://", 1);
		let Some(path) = url.strip_prefix(BASE_URL) else {
			return Ok(None);
		};
		let path = path.split(['?', '#']).next().unwrap_or_default();
		let first = path.trim_matches('/').split('/').next().unwrap_or_default();
		if first.is_empty() || LISTING_PATHS.contains(&first) {
			return Ok(None);
		}
		if first == "reader" {
			// A reader page names its book in the page data.
			let data = Self::fetch_data(&format!("{BASE_URL}{path}"))?;
			return Ok(string(&data["props"]["book"]["url"]).map(|book| DeepLinkResult::Manga { key: path_key(&book) }));
		}
		Ok(Some(DeepLinkResult::Manga { key: path.to_owned() }))
	}
}

register_source!(
	Hentai2Read,
	ListingProvider,
	Home,
	ImageRequestProvider,
	DeepLinkHandler
);
