#![no_std]
use aidoku::{
	Listing, Manga, MangaPageResult, Result, Source,
	alloc::{String, Vec, format, string::ToString, vec},
	helpers::string::StripPrefixOrSelf,
	imports::{
		html::Document,
		net::Request,
	},
	prelude::*,
};
use madara::{
	Impl, LoadMoreStrategy, Madara, Params,
	helpers::{self, ElementImageAttr},
};

const BASE_URL: &str = "https://novelcrow.com";
const CARD_SELECTOR: &str =
	"div.page-item-detail, div.c-tabs-item__content, .manga__item, .manga-item";

// Per listing order: which URL served page one and its first title, so later
// pages use the same URL and a site that ignores `/page/N/` can't repeat page one.
static mut FIRST_PAGES: Vec<(String, usize, String)> = Vec::new();

struct NovelCrow;

impl NovelCrow {
	// Every Madara card on the page; failing that, any `/comic/<slug>/` link,
	// whatever markup the page wraps it in.
	fn entries(&self, params: &Params, html: &Document) -> Vec<Manga> {
		let mut entries: Vec<Manga> = Vec::new();
		if let Some(cards) = html.select(CARD_SELECTOR) {
			for card in cards {
				if let Some(manga) = self.parse_manga_element(params, card)
					&& !entries.iter().any(|seen| seen.key == manga.key)
				{
					entries.push(manga);
				}
			}
		}
		if !entries.is_empty() {
			return entries;
		}
		let Some(links) = html.select("a[href*=/comic/]") else {
			return entries;
		};
		for link in links {
			let Some(href) = link.attr("abs:href").or_else(|| link.attr("href")) else {
				continue;
			};
			let path = href.strip_prefix_or_self(BASE_URL);
			let path = path.split(['?', '#']).next().unwrap_or_default();
			let segments: Vec<&str> = path.split('/').filter(|part| !part.is_empty()).collect();
			if segments.len() != 2 || segments[0] != "comic" || matches!(segments[1], "page" | "feed") {
				continue;
			}
			let key = format!("/comic/{}/", segments[1]);
			let image = link.select_first("img");
			let title = link
				.attr("title")
				.or_else(|| link.text())
				.or_else(|| image.as_ref().and_then(|img| img.attr("alt")))
				.map(|text| text.trim().to_string())
				.filter(|text| !text.is_empty());
			let cover = image.and_then(|img| img.img_attr(false));
			if let Some(existing) = entries.iter_mut().find(|seen| seen.key == key) {
				if existing.cover.is_none() {
					existing.cover = cover;
				}
				if existing.title.is_empty()
					&& let Some(title) = title
				{
					existing.title = title;
				}
			} else {
				entries.push(Manga {
					key,
					title: title.unwrap_or_default(),
					cover,
					..Default::default()
				});
			}
		}
		entries.retain(|manga| !manga.title.is_empty());
		entries
	}
}

impl Impl for NovelCrow {
	fn new() -> Self {
		Self
	}

	// Built on the official Aidoku Madara template. Chapters come from the
	// `/comic/<slug>/ajax/chapters/` endpoint, as in Keiyoushi's NovelCrow.
	// NovelCrow does not answer the `madara_load_more` admin-ajax action, so
	// paging always stays on plain GET pages.
	fn params(&self) -> Params {
		Params {
			base_url: BASE_URL.into(),
			source_path: "comic".into(),
			use_new_chapter_endpoint: true,
			use_load_more_request: LoadMoreStrategy::Never,
			details_author_selector: "div.author-content > a, div.manga-authors > a, div.artist-content > a".into(),
			..Default::default()
		}
	}

	fn modify_request(&self, _params: &Params, request: Request) -> Result<Request> {
		Ok(request.header("Referer", &format!("{BASE_URL}/")))
	}

	// Listings try the home page list (what the Home tab loads), then the
	// `/comic/` archive Keiyoushi uses, then the search page, and keep the first
	// that has titles. Listing ids from earlier versions ("popular", "recent") stay.
	fn get_manga_list(&self, params: &Params, listing: Listing, page: i32) -> Result<MangaPageResult> {
		let order = match listing.id.as_str() {
			"popular" | "views" => "views",
			"recent" | "latest" => "latest",
			"trending" => "trending",
			"new-manga" | "new" => "new-manga",
			"rating" => "rating",
			"alphabet" => "alphabet",
			_ => bail!("Unknown listing"),
		};
		let paged = if page > 1 { format!("page/{page}/") } else { String::new() };
		let urls = [
			format!("{BASE_URL}/{paged}?m_orderby={order}"),
			format!("{BASE_URL}/comic/{paged}?m_orderby={order}"),
			format!("{BASE_URL}/{paged}?s=&post_type=wp-manga&m_orderby={order}"),
		];
		// wasm runs single-threaded
		let first_pages = unsafe { &mut *(&raw mut FIRST_PAGES) };
		let known = first_pages.iter().find(|(id, ..)| id == order).map(|(_, index, key)| (*index, key.clone()));
		let start = if page > 1 { known.as_ref().map(|(index, _)| *index).unwrap_or(0) } else { 0 };
		let mut failure = None;
		for (index, url) in urls.iter().enumerate().skip(start) {
			let response = match Request::get(url) {
				Ok(request) => match self.send_request(params, request) {
					Ok(response) => response,
					Err(error) => {
						failure = Some(error);
						continue;
					}
				},
				Err(error) => {
					failure = Some(error.into());
					continue;
				}
			};
			let status = response.status_code();
			// Paging past the end answers 404.
			if page > 1 && status == 404 {
				return Ok(MangaPageResult { entries: Vec::new(), has_next_page: false });
			}
			if !(200..300).contains(&status) {
				failure = Some(error!("HTTP {status}"));
				continue;
			}
			let Ok(html) = response.get_html() else { continue };
			let entries = self.entries(params, &html);
			if entries.is_empty() {
				continue;
			}
			let first = entries[0].key.clone();
			if page == 1 {
				first_pages.retain(|(id, ..)| id != order);
				first_pages.push((order.into(), index, first));
			} else if known.as_ref().is_some_and(|(_, key)| *key == first) {
				return Ok(MangaPageResult { entries: Vec::new(), has_next_page: false });
			}
			let has_next_page = helpers::has_next_page(params, &html, page)
				|| html.select_first("nav.navigation-ajax, a.next, a[rel=next]").is_some()
				|| entries.len() >= 10;
			return Ok(MangaPageResult { entries, has_next_page });
		}
		match failure {
			Some(error) if page == 1 => Err(error),
			_ => Ok(MangaPageResult { entries: vec![], has_next_page: false }),
		}
	}
}

register_source!(
	Madara<NovelCrow>,
	ListingProvider,
	Home,
	DynamicFilters,
	ImageRequestProvider,
	DeepLinkHandler
);
