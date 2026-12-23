// Example Midoku video module: classic cartoons from the Internet Archive.
// See docs/VideoModules.md for the format.
const BASE = 'https://archive.org';
const COLLECTION = 'collection:(animationandcartoons OR classic_cartoons) AND mediatype:movies';

async function search(terms, sort) {
  const params = [
    `q=${encodeURIComponent(terms ? `${COLLECTION} AND title:(${terms})` : COLLECTION)}`,
    'fl[]=identifier', 'fl[]=title', `sort[]=${encodeURIComponent(sort)}`, 'rows=40', 'page=1', 'output=json',
  ];
  const response = await fetchv2(`${BASE}/advancedsearch.php?${params.join('&')}`);
  const data = await response.json();
  return data.response.docs.map((item) => ({
    title: String(item.title),
    image: `${BASE}/services/img/${item.identifier}`,
    href: `${BASE}/details/${item.identifier}`,
  }));
}

const identifier = (url) => url.match(/\/details\/([^/?#]+)/)[1];
const metadata = async (id) => (await fetchv2(`${BASE}/metadata/${id}`)).json();
const plain = (html) => String(Array.isArray(html) ? html.join('\n') : html ?? '').replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();

// Midoku extra: rows for the Watch page.
async function homeSections() {
  const [popular, recent] = await Promise.all([search('', 'week desc'), search('', 'publicdate desc')]);
  return JSON.stringify([{ title: 'Popular this week', items: popular }, { title: 'Recently added', items: recent }]);
}

async function searchResults(keyword) {
  const words = keyword.replace(/[^\p{L}\p{N}\s]/gu, ' ').trim();
  return JSON.stringify(words ? await search(words, 'downloads desc') : []);
}

async function extractDetails(url) {
  const { metadata: info } = await metadata(identifier(url));
  return JSON.stringify([{ description: plain(info.description), aliases: plain(info.creator), airdate: String(info.date ?? info.year ?? '') }]);
}

async function extractEpisodes(url) {
  const id = identifier(url);
  const { files } = await metadata(id);
  const videos = files.filter((file) => /\.(mp4|m4v)$/i.test(file.name));
  // An item can hold several encodes of one video; keep the first of each.
  const seen = new Set();
  const unique = videos.filter((file) => {
    const key = (file.original ?? file.name).replace(/(_512kb|\.ia)?\.[^.]+$/i, '');
    return !seen.has(key) && seen.add(key);
  });
  return JSON.stringify(unique.map((file, index) => ({
    number: index + 1,
    title: file.title ?? file.name.replace(/(_512kb)?\.[^.]+$/, '').replace(/_/g, ' '),
    href: `${BASE}/download/${id}/${file.name.split('/').map(encodeURIComponent).join('/')}`,
  })));
}

async function extractStreamUrl(url) {
  return JSON.stringify({ stream: url, subtitles: null });
}
