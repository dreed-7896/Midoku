#![no_std]

use aidoku::{
	alloc::{borrow::ToOwned, format, string::{String, ToString}, vec, vec::Vec},
	imports::{html::Element, net::Request, std::{current_date, parse_date_with_options}},
	prelude::*,
	Chapter, ContentRating, DeepLinkHandler, DeepLinkResult, FilterValue, ImageRequestProvider,
	Home, HomeComponent, HomeComponentValue, HomeLayout, Listing, ListingProvider, Manga,
	MangaPageResult, MangaStatus, Page, PageContent, Result, Source, UpdateStrategy,
};
use core::marker::PhantomData;

#[derive(Clone, Copy)]
pub struct Params {
	pub base_url: &'static str,
	pub manga_path: &'static str,
	pub popular_order: &'static str,
	pub latest_order: &'static str,
	pub ajax_chapters: bool,
	/// Site theme selectors tried before the generic Madara ones (empty = none).
	pub card_selector: &'static str,
	pub card_link_selector: &'static str,
	pub cover_selector: &'static str,
	pub status_selector: &'static str,
	pub genre_selector: &'static str,
	pub author_selector: &'static str,
	pub artist_selector: &'static str,
	/// Element inside a chapter row that holds only the chapter's name.
	pub chapter_name_selector: &'static str,
}

impl Params {
	pub const fn new(base_url: &'static str, manga_path: &'static str) -> Self {
		Self {
			base_url,
			manga_path,
			popular_order: "views",
			latest_order: "latest",
			ajax_chapters: false,
			card_selector: "",
			card_link_selector: "",
			cover_selector: "",
			status_selector: "",
			genre_selector: "",
			author_selector: "",
			artist_selector: "",
			chapter_name_selector: "",
		}
	}
}

const CARD_SELECTOR: &str = "div.page-item-detail, .manga__item, .c-tabs-item__content, .manga-item";
const CARD_LINK_SELECTOR: &str = ".post-title a, a.manga-item__link, h3 a, h2 a";

/// `specific, generic` when the site supplies its own selector.
fn with_site(site: &str, generic: &str) -> String {
	if site.is_empty() { generic.into() } else { format!("{site}, {generic}") }
}

pub trait Impl {
	fn new() -> Self;
	fn params(&self) -> Params;
}

pub struct Madara<I: Impl> {
	inner: I,
	_marker: PhantomData<I>,
}

impl<I: Impl> Madara<I> {
	fn params(&self) -> Params {
		self.inner.params()
	}

	fn absolute_url(&self, value: &str) -> String {
		if value.starts_with("http://") || value.starts_with("https://") {
			value.into()
		} else if value.starts_with('/') {
			format!("{}{}", self.params().base_url, value)
		} else {
			format!("{}/{}", self.params().base_url, value)
		}
	}

	fn manga_key(&self, url: String) -> String {
		url.strip_prefix(self.params().base_url)
			.map(ToOwned::to_owned)
			.unwrap_or(url)
	}

	fn image_url(&self, element: &Element) -> Option<String> {
		for key in ["data-src", "data-lazy-src", "data-cfsrc", "data-manga-src"] {
			if let Some(value) = element.attr(key) {
				let value = value.trim();
				if !value.is_empty() {
					return Some(self.absolute_url(value));
				}
			}
		}
		if let Some(srcset) = element.attr("srcset") {
			if let Some(candidate) = srcset
				.split(',')
				.filter_map(|part| part.split_whitespace().next())
				.filter(|part| !part.is_empty())
				.next_back()
			{
				return Some(self.absolute_url(candidate));
			}
		}
		element
			.attr("abs:src")
			.or_else(|| element.attr("src"))
			.filter(|value| !value.trim().is_empty())
			.map(|value| self.absolute_url(value.trim()))
	}

	fn parse_cards(&self, document: &aidoku::imports::html::Document) -> Vec<Manga> {
		document
			.select(with_site(self.params().card_selector, CARD_SELECTOR))
			.map(|elements| {
				let link_selector = with_site(self.params().card_link_selector, CARD_LINK_SELECTOR);
				let mut seen: Vec<String> = Vec::new();
				elements
					.filter_map(|element| {
						let link = element.select_first(&link_selector)?;
						let title = element_title(&link)?;
						if title.is_empty() {
							return None;
						}
						let href = link.attr("abs:href").or_else(|| link.attr("href"))?;
						let key = self.manga_key(self.absolute_url(&href));
						// Nested card selectors can match the same title twice.
						if seen.contains(&key) {
							return None;
						}
						seen.push(key.clone());
						let cover = element.select_first("img").and_then(|image| self.image_url(&image));
						Some(Manga {
							key,
							title,
							cover,
							content_rating: ContentRating::NSFW,
							..Default::default()
						})
					})
					.collect()
			})
			.unwrap_or_default()
	}

	fn browse(&self, order: &str, page: i32, query: Option<&str>) -> Result<MangaPageResult> {
		let params = self.params();
		let mut url = if query.is_some() {
			if page > 1 {
				format!("{}/page/{page}/", params.base_url)
			} else {
				format!("{}/", params.base_url)
			}
		} else if page > 1 {
			format!("{}/{}/page/{page}/", params.base_url, params.manga_path)
		} else {
			format!("{}/{}/", params.base_url, params.manga_path)
		};

		let mut query_params = aidoku::helpers::uri::QueryParameters::new();
		if let Some(query) = query.filter(|query| !query.trim().is_empty()) {
			query_params.push("s", Some(query));
			query_params.push("post_type", Some("wp-manga"));
		}
		if !order.is_empty() {
			query_params.push("m_orderby", Some(order));
		}
		if !query_params.is_empty() {
			url.push('?');
			url.push_str(&query_params.to_string());
		}

		let document = Request::get(url)?.html()?;
		let entries = self.parse_cards(&document);
		let has_next_page = document
			.select_first("div.nav-previous, a.nextpostslink, a[rel=next], .pagination .next, #navigation-ajax")
			.is_some();
		Ok(MangaPageResult { entries, has_next_page })
	}

	fn parse_chapters(
		&self,
		document: &aidoku::imports::html::Document,
		manga_url: &str,
	) -> Vec<Chapter> {
		document
			.select("li.wp-manga-chapter")
			.map(|elements| {
				elements
					.filter_map(|element| {
						let link = element.select_first("a")?;
						let raw_href = link.attr("href").unwrap_or_default();
						// Locked chapters link to "#" until bought.
						if raw_href.trim().starts_with('#') || raw_href.trim().starts_with("javascript:") {
							return None;
						}
						let href = link.attr("abs:href").or_else(|| link.attr("href"))?;
						let name_selector = self.params().chapter_name_selector;
						let title = (!name_selector.is_empty())
							.then(|| element.select_first(name_selector).and_then(|name| name.text()))
							.flatten()
							.or_else(|| link.text())
							.map(|text| clean_chapter_title(&text))
							.filter(|text| !text.is_empty());
						let chapter_number = title.as_deref().and_then(chapter_number_from_title);
						let release = element.select_first(".chapter-release-date, .chapter-release, [class*=chapter-date], [class*=-ct-date], time");
						let date_uploaded = element
							.select_first("span a[title]")
							.and_then(|date| date.attr("title"))
							.and_then(|value| parse_release_date(&value))
							.or_else(|| release.and_then(|release| {
							release.attr("datetime").and_then(|value| parse_release_date(&value))
								.or_else(|| release.attr("title").and_then(|value| parse_release_date(&value)))
								.or_else(|| release.select_first("[datetime]").and_then(|date| date.attr("datetime")).and_then(|value| parse_release_date(&value)))
								.or_else(|| release.select_first("[title]").and_then(|date| date.attr("title")).and_then(|value| parse_release_date(&value)))
								.or_else(|| release.text().and_then(|value| parse_release_date(&value)))
						}));
						Some(Chapter {
							key: self.absolute_url(&href),
							title,
							chapter_number,
							date_uploaded,
							url: Some(self.absolute_url(&href)),
							language: Some("en".into()),
							..Default::default()
						})
					})
					.collect::<Vec<_>>()
			})
			.unwrap_or_else(|| {
				vec![Chapter {
					key: manga_url.into(),
					title: Some("Chapter".into()),
					chapter_number: Some(1.0),
					url: Some(manga_url.into()),
					language: Some("en".into()),
					..Default::default()
				}]
			})
	}
}

impl<I: Impl> Source for Madara<I> {
	fn new() -> Self {
		Self {
			inner: I::new(),
			_marker: PhantomData,
		}
	}

	fn get_search_manga_list(
		&self,
		query: Option<String>,
		page: i32,
		_filters: Vec<FilterValue>,
	) -> Result<MangaPageResult> {
		self.browse("", page, query.as_deref())
	}

	fn get_manga_update(
		&self,
		mut manga: Manga,
		_needs_details: bool,
		needs_chapters: bool,
	) -> Result<Manga> {
		let manga_url = self.absolute_url(&manga.key);
		let document = Request::get(&manga_url)?.html()?;

		let params = self.params();
		manga.title = document
			.select_first("div.post-title h3, div.post-title h1, #manga-title > h1, h1")
			.and_then(|element| element_title(&element))
			.unwrap_or(manga.title);
		manga.cover = document
			.select_first(with_site(params.cover_selector, "div.summary_image img, .summary_image img, .manga-thumb img"))
			.and_then(|element| self.image_url(&element))
			.or(manga.cover);
		manga.authors = collect_text(
			&document,
			&with_site(params.author_selector, "div.author-content > a, div.manga-authors > a, a[href*='/author/']"),
		);
		manga.artists = collect_text(
			&document,
			&with_site(params.artist_selector, "div.artist-content > a, a[href*='/artist/']"),
		);
		if manga.authors.is_none() {
			manga.authors = manga.artists.clone();
		}
		manga.description = document
			.select_first("div.description-summary div.summary__content, div.summary_content div.post-content_item > h5 + div, div.summary_content div.manga-excerpt, .description-summary")
			.and_then(|element| element.text())
			.filter(|value| !value.trim().is_empty());
		manga.tags = collect_text(
			&document,
			&with_site(params.genre_selector, "div.genres-content a, div.tags-content a, a[href*='/manga-genre/'], a[href*='/tag/']"),
		);
		let site_status = (!params.status_selector.is_empty())
			.then(|| document.select_first(params.status_selector).and_then(|element| element.text()))
			.flatten();
		manga.status = site_status
			.or_else(|| {
				document
					.select("div.summary-content, div.summary-heading:contains(Status) + div")
					.and_then(|mut elements| elements.next_back())
					.and_then(|element| element.text())
			})
			.map(|status| status_from_text(&status))
			.unwrap_or(MangaStatus::Unknown);
		manga.url = Some(manga_url.clone());
		manga.content_rating = ContentRating::NSFW;

		if needs_chapters {
			let chapter_document = if self.params().ajax_chapters {
				Request::post(format!("{}/ajax/chapters/", manga_url.trim_end_matches('/')))?
					.header("X-Requested-With", "XMLHttpRequest")
					.header("Referer", manga_url.as_str())
					.body("")
					.html()?
			} else {
				document
			};
			manga.chapters = Some(self.parse_chapters(&chapter_document, &manga_url));
		}

		Ok(manga)
	}

	fn get_page_list(&self, _manga: Manga, chapter: Chapter) -> Result<Vec<Page>> {
		let chapter_url = self.absolute_url(&chapter.key);
		let document = Request::get(&chapter_url)?.html()?;
		let pages = document
			.select("div.page-break img, li.blocks-gallery-item img, .reading-content img, .chapter-content img")
			.map(|elements| {
				elements
					.filter_map(|element| self.image_url(&element))
					.map(|url| Page {
						content: PageContent::url(url),
						..Default::default()
					})
					.collect::<Vec<_>>()
			})
			.unwrap_or_default();
		if pages.is_empty() {
			bail!("No pages found. The website layout may have changed.");
		}
		Ok(pages)
	}
}

impl<I: Impl> ListingProvider for Madara<I> {
	fn get_manga_list(&self, listing: Listing, page: i32) -> Result<MangaPageResult> {
		match listing.id.as_str() {
			"popular" => self.browse(self.params().popular_order, page, None),
			"latest" | "recent" => self.browse(self.params().latest_order, page, None),
			_ => bail!("Unknown listing"),
		}
	}
}

impl<I: Impl> Home for Madara<I> {
	fn get_home(&self) -> Result<HomeLayout> {
		let params = self.params();
		let popular = self.browse(params.popular_order, 1, None)?.entries;
		let latest = self.browse(params.latest_order, 1, None)?.entries;
		Ok(home_layout(popular, latest))
	}
}

pub fn home_layout(popular: Vec<Manga>, latest: Vec<Manga>) -> HomeLayout {
	HomeLayout {
		components: vec![
			HomeComponent {
				title: Some("Popular".into()),
				subtitle: None,
				value: HomeComponentValue::BigScroller {
					entries: popular,
					auto_scroll_interval: Some(6.0),
				},
			},
			HomeComponent {
				title: Some("Latest Updates".into()),
				subtitle: None,
				value: HomeComponentValue::MangaList {
					ranking: false,
					page_size: Some(20),
					entries: latest.into_iter().map(Into::into).collect(),
					listing: Some(Listing {
						id: "latest".into(),
						name: "Latest".into(),
						..Default::default()
					}),
				},
			},
		],
	}
}

impl<I: Impl> ImageRequestProvider for Madara<I> {
	fn get_image_request(
		&self,
		url: String,
		_context: Option<aidoku::PageContext>,
	) -> Result<Request> {
		Ok(Request::get(url)?.header("Referer", self.params().base_url))
	}
}

impl<I: Impl> DeepLinkHandler for Madara<I> {
	fn handle_deep_link(&self, url: String) -> Result<Option<DeepLinkResult>> {
		Ok(url
			.strip_prefix(self.params().base_url)
			.filter(|path| path.contains(&format!("/{}/", self.params().manga_path)))
			.map(|path| DeepLinkResult::Manga { key: path.into() }))
	}
}

fn collect_text(
	document: &aidoku::imports::html::Document,
	selector: &str,
) -> Option<Vec<String>> {
	document.select(selector).and_then(|elements| {
		let mut values: Vec<String> = Vec::new();
		for text in elements.filter_map(|element| element.text()) {
			let text = text.trim();
			if !text.is_empty() && !text.eq_ignore_ascii_case("updating") && !values.iter().any(|value| value == text) {
				values.push(text.to_owned());
			}
		}
		(!values.is_empty()).then_some(values)
	})
}

fn status_from_text(value: &str) -> MangaStatus {
	let value = value.to_ascii_lowercase();
	if value.contains("completed") || value.contains("complete") {
		MangaStatus::Completed
	} else if value.contains("ongoing") || value.contains("on-going") {
		MangaStatus::Ongoing
	} else if value.contains("hiatus") || value.contains("hold") {
		MangaStatus::Hiatus
	} else if value.contains("cancel") {
		MangaStatus::Cancelled
	} else {
		MangaStatus::Unknown
	}
}

/// A title without badge children ("HOT", "NEW"). Some themes nest part of the
/// name in a child element (APC's "Title [<span>Artist</span>]"), which the
/// element's own text would leave as empty brackets, so those use the full text.
fn element_title(element: &aidoku::imports::html::Element) -> Option<String> {
	let own = element.own_text().map(|text| text.split_whitespace().collect::<Vec<_>>().join(" ")).unwrap_or_default();
	let title = if own.is_empty() || own.contains("[]") || own.contains("()") {
		let full = element.text()?;
		let mut words: Vec<&str> = full.split_whitespace().collect();
		while words.len() > 1 && ["hot", "new", "end"].iter().any(|badge| words[0].eq_ignore_ascii_case(badge)) {
			words.remove(0);
		}
		words.join(" ")
	} else {
		own
	};
	let title = title.replace(" []", "").replace("[]", "").replace(" ()", "").replace("()", "");
	let title = title.trim();
	(!title.is_empty()).then(|| title.into())
}

/// Strips list decorations (a "NEW" badge, a leading page count) that some
/// themes put inside the chapter link.
pub fn clean_chapter_title(value: &str) -> String {
	let words: Vec<&str> = value.split_whitespace().collect();
	let mut index = 0;
	while index < words.len() {
		let word = words[index];
		if word.eq_ignore_ascii_case("new") || word.eq_ignore_ascii_case("hot") {
			index += 1;
		} else if word.chars().all(|ch| ch.is_ascii_digit())
			&& words.get(index + 1).is_some_and(|unit| {
				["pages", "page", "pgs", "p"].iter().any(|known| unit.eq_ignore_ascii_case(known))
			})
		{
			index += 2;
		} else {
			break;
		}
	}
	// Never strip the whole title (a chapter literally named "New").
	if index >= words.len() {
		return words.join(" ");
	}
	words[index..].join(" ")
}

fn number_at(value: &str) -> Option<f32> {
	let mut found = String::new();
	for ch in value.chars() {
		if ch.is_ascii_digit() || (ch == '.' && !found.is_empty() && !found.contains('.')) {
			found.push(ch);
		} else {
			break;
		}
	}
	found.trim_end_matches('.').parse().ok()
}

/// Chapter number from a title: "Chapter 12", "Ch. 3.5", "Episode 4", else a
/// leading number ("2 . Title"). Bracketed credits and volume numbers are ignored.
pub fn chapter_number_from_title(value: &str) -> Option<f32> {
	let mut text = String::new();
	let mut depth = 0;
	for ch in value.to_ascii_lowercase().chars() {
		match ch {
			'[' | '(' | '{' => depth += 1,
			']' | ')' | '}' => depth = (depth as i32 - 1).max(0) as usize,
			_ if depth == 0 => text.push(ch),
			_ => {}
		}
	}
	for keyword in ["chapter", "chap.", "chap", "ch.", "ch", "episode", "ep.", "ep", "part"] {
		let mut search = text.as_str();
		while let Some(index) = search.find(keyword) {
			let before_ok = search[..index].chars().next_back().is_none_or(|ch| !ch.is_ascii_alphabetic());
			let after = search[index + keyword.len()..].trim_start_matches([' ', '.', '#', ':', '-']);
			if before_ok
				&& let Some(number) = number_at(after)
			{
				return Some(number);
			}
			search = &search[index + keyword.len()..];
		}
	}
	// Skip a leading volume marker, then take the first number.
	let mut rest = text.trim_start();
	for prefix in ["volume", "vol.", "vol"] {
		if let Some(after) = rest.strip_prefix(prefix) {
			let after = after.trim_start_matches([' ', '.']);
			let digits = after.chars().take_while(|ch| ch.is_ascii_digit() || *ch == '.').count();
			rest = &after[digits..];
			break;
		}
	}
	let start = rest.find(|ch: char| ch.is_ascii_digit())?;
	number_at(&rest[start..])
}

/// Dates supplied by the website only; absent/unrecognized dates remain absent.
pub fn parse_release_date(value: &str) -> Option<i64> {
	let value = value.trim();
	if value.is_empty() { return None; }
	for format in [
		"yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX", "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
		"yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd",
		"MMMM d, yyyy", "MMM d, yyyy", "d MMMM yyyy", "d MMM yyyy", "MM/dd/yyyy",
	] {
		if let Some(timestamp) = parse_date_with_options(value, format, "en_US_POSIX", "UTC") {
			return Some(timestamp);
		}
	}
	let lower = value.to_ascii_lowercase();
	let seconds = if lower == "today" { Some(0) }
		else if lower == "yesterday" { Some(86_400) }
		else if lower.ends_with("ago") {
			let mut words = lower.split_whitespace();
			let count: i64 = words.next()?.parse().ok()?;
			let unit = words.next()?;
			let multiplier = match unit {
				"second" | "seconds" => 1,
				"minute" | "minutes" => 60,
				"hour" | "hours" => 3_600,
				"day" | "days" => 86_400,
				"week" | "weeks" => 604_800,
				_ => return None,
			};
			(count >= 0).then(|| count.checked_mul(multiplier)).flatten()
		} else { None };
	seconds.and_then(|seconds| current_date().checked_sub(seconds))
}
