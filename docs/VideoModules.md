# Video modules

Home → **Watch** plays video from modules: a JSON manifest and a JavaScript file, in the format of the iOS app
[Sora](https://soradocs.readthedocs.io). Add one under Watch → Modules by its manifest's address. A JSON list of
manifests, or of their addresses, also works. Only streaming is supported; there are no downloads.

`modules/internet-archive` is a complete example that uses public cartoons.

## Manifest

```json
{
  "sourceName": "Example",
  "iconUrl": "https://example.com/icon.png",
  "author": { "name": "You" },
  "version": "1.0.0",
  "language": "English",
  "baseUrl": "https://example.com/",
  "searchBaseUrl": "https://example.com/search?q=%s",
  "scriptUrl": "module.js",
  "asyncJS": true
}
```

`scriptUrl` may be relative to the manifest. With `asyncJS: true` each function gets the keyword or address and does its
own requests. Without it, Midoku loads the page and passes its HTML.

## Functions

Each may be async and returns JSON text.

| Function | Gets | Returns |
| --- | --- | --- |
| `searchResults` | keyword | `[{ title, image, href }]` |
| `extractDetails` | title address | `[{ description, aliases, airdate }]` |
| `extractEpisodes` | title address | `[{ href, number, title }]` |
| `extractStreamUrl` | episode address | an address, or `{ streams: [{ title, streamUrl, headers }], subtitles }` |
| `homeSections` | nothing | `[{ title, items: [search results] }]`. Optional, Midoku only: rows for the Watch page |

Scripts can use `fetch(url, headers)`, which returns text, `fetchv2(url, headers, method, body)`, which returns a response
with `text()`, `json()`, `status` and `headers`, plus `console.log`, `atob`, `btoa`, timers and `URLSearchParams`. There is no page or DOM.

## Content

Midoku hides titles that are marked as sexualising minors, whichever module lists them.
