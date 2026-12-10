#![no_std]

use aidoku::{prelude::*, DeepLinkHandler, Home, ImageRequestProvider, ListingProvider, Source};
use midoku_madara::{Impl, Madara, Params};

struct NovelCrow;

impl Impl for NovelCrow {
	fn new() -> Self {
		Self
	}

	fn params(&self) -> Params {
		Params {
			popular_order: "trending",
			ajax_chapters: true,
			..Params::new("https://novelcrow.com", "comic")
		}
	}
}

register_source!(
	Madara<NovelCrow>,
	ListingProvider,
	Home,
	ImageRequestProvider,
	DeepLinkHandler
);
