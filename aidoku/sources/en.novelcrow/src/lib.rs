#![no_std]
use aidoku::{
	FilterValue, Listing, MangaPageResult, Result, Source, alloc::vec, prelude::*,
};
use madara::{Impl, Madara, Params, helpers::SORTS};

const BASE_URL: &str = "https://novelcrow.com";

struct NovelCrow;

impl Impl for NovelCrow {
	fn new() -> Self {
		Self
	}

	// Built on the official Aidoku Madara template. Chapters come from the
	// `/comic/<slug>/ajax/chapters/` endpoint, as in Keiyoushi's NovelCrow.
	fn params(&self) -> Params {
		Params {
			base_url: BASE_URL.into(),
			source_path: "comic".into(),
			use_new_chapter_endpoint: true,
			details_author_selector: "div.author-content > a, div.manga-authors > a, div.artist-content > a".into(),
			..Default::default()
		}
	}

	// Keep the listing ids published by earlier versions ("popular", "recent").
	fn get_manga_list(&self, params: &Params, listing: Listing, page: i32) -> Result<MangaPageResult> {
		let sort = match listing.id.as_str() {
			"popular" => "views",
			"recent" => "latest",
			other => other,
		};
		let Some(index) = SORTS.iter().position(|value| !value.is_empty() && *value == sort) else {
			bail!("Unknown listing");
		};
		self.get_search_manga_list(
			params,
			None,
			page,
			vec![FilterValue::Sort { id: params.order_parameter.clone().into(), index: index as i32, ascending: false }],
		)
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
