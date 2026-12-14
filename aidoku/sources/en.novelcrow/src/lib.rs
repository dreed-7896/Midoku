#![no_std]
use aidoku::{
	Listing, Manga, MangaPageResult, Result, Source,
	alloc::{String, Vec},
	imports::net::Request,
	prelude::*,
};
use madara::{Impl, LoadMoreStrategy, Madara, Params, helpers};

const BASE_URL: &str = "https://novelcrow.com";
const ARCHIVE_ITEM_SELECTOR: &str = "div.page-item-detail, div.c-tabs-item__content, .manga__item";

struct NovelCrow;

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

	// Listings browse the `/comic/` archive with `m_orderby`, as earlier versions did.
	// Keep the listing ids they published ("popular", "recent").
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
		let url = if page > 1 {
			format!("{BASE_URL}/comic/page/{page}/?m_orderby={order}")
		} else {
			format!("{BASE_URL}/comic/?m_orderby={order}")
		};
		let response = self.send_request(params, Request::get(url)?)?;
		// Paging past the last archive page answers 404.
		if page > 1 && response.status_code() == 404 {
			return Ok(MangaPageResult { entries: Vec::new(), has_next_page: false });
		}
		let html = helpers::checked(response)?.get_html()?;
		let mut seen: Vec<String> = Vec::new();
		let entries: Vec<Manga> = html
			.select(ARCHIVE_ITEM_SELECTOR)
			.map(|items| {
				items
					.filter_map(|item| self.parse_manga_element(params, item))
					.filter(|manga| {
						if seen.contains(&manga.key) {
							return false;
						}
						seen.push(manga.key.clone());
						true
					})
					.collect()
			})
			.unwrap_or_default();
		let has_next_page = !entries.is_empty() && helpers::has_next_page(params, &html, page);
		Ok(MangaPageResult { entries, has_next_page })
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
