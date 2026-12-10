#![no_std]

use aidoku::{prelude::*, DeepLinkHandler, Home, ImageRequestProvider, ListingProvider, Source};
use midoku_madara::{Impl, Madara, Params};

struct AllPornComic;

impl Impl for AllPornComic {
	fn new() -> Self {
		Self
	}

	// The site moved to a custom "mdr" theme; selectors follow Keiyoushi's AllPornComic.
	fn params(&self) -> Params {
		Params {
			card_selector: "div.page-item-detail, .mdr-sr-card",
			card_link_selector: ".mdr-cg-title a, .mdr-sr-title a",
			cover_selector: ".mdr-ci-cover img",
			status_selector: ".mdr-ci-pill[class*=status-]",
			genre_selector: ".mdr-ci-details dt:contains(Genre) + dd a",
			author_selector: ".mdr-ci-details dt:contains(Author) + dd a",
			artist_selector: ".mdr-ci-details dt:contains(Artist) + dd a",
			chapter_name_selector: ".mdr-ct-name",
			..Params::new("https://allporncomic.com", "porncomic")
		}
	}
}

register_source!(
	Madara<AllPornComic>,
	ListingProvider,
	Home,
	ImageRequestProvider,
	DeepLinkHandler
);
