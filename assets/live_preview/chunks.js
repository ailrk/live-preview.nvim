// Split markdown source into independently renderable chunks, one per
// top-level block of the document tree.
//
// The tree comes from markdown-it's own block parser, so chunk boundaries are
// exactly where markdown-it puts block boundaries and a chunk renders the same
// on its own as inside the whole document. The block parse is the cheap part
// of rendering (no inline parsing, no HTML); only chunks whose text changed
// get fully rendered.
//
// Top-level block parsing is stateless across blocks: the blocks from a chunk
// start onward depend only on the lines from there on. So after an edit only
// a window of lines around it needs parsing (parseRegion), as long as the
// window ends at a clean cut (see isCleanEnd).

const VOID_TAGS = new Set([
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
    'link', 'meta', 'param', 'source', 'track', 'wbr',
]);
const TAG = /<(\/?)([A-Za-z][\w-]*)(?:"[^"]*"|'[^']*'|[^'">])*?(\/?)>/g;
const LIST_MARKER = /^([-*+]|\d{1,9}[.)])(\s|$)/;

// Net number of HTML elements a raw HTML block leaves open.
function htmlDepthDelta(html) {
    let d = 0;
    for (const m of html.matchAll(TAG)) {
        if (m[3] || VOID_TAGS.has(m[2].toLowerCase())) continue;
        d += m[1] ? -1 : 1;
    }
    return d;
}

// Block-parse lines [s, e) on their own; `s` must be a chunk start (or 0).
// Returns {
//   chunks: [{start, end}] covering [s, e), absolute line numbers,
//   text: the region's source,
//   references: reference definitions found in the region,
//   clean: whether parsing the whole document would put a chunk boundary at
//          `e` too, i.e. the chunks from `e` on are unaffected by [s, e).
// }
export function parseRegion(md, lines, s, e) {
    const text = lines.slice(s, e).join('\n');
    // Inside the document the region ends with a line break. Without it
    // markdown-it drops a trailing blank line, and a construct running to
    // the cut (unclosed fence, raw HTML) would end a line short of it.
    const src = e < lines.length ? text + '\n' : text;
    // Front matter only exists at the top of the document.
    const env = s === 0 ? {} : { lpNoFrontMatter: true };
    const tokens = [];
    md.block.parse(src, md, env, tokens);

    const chunks = [];
    let start = s;
    let depth = 0;      // HTML elements left open by raw HTML blocks
    let last = null;    // last top-level token
    for (const t of tokens) {
        if (t.level !== 0 || t.nesting === -1 || !t.map) continue;
        last = t;
        const tStart = t.map[0] + s;
        // A raw HTML block may open an element (<details>, <div>) that
        // following markdown blocks render inside; keep them in one chunk
        // until it is closed, or the browser would close it early.
        if (depth === 0 && tStart > start) {
            chunks.push({ start, end: tStart });
            start = tStart;
        }
        if (t.type === 'html_block') depth = Math.max(0, depth + htmlDepthDelta(t.content));
    }
    chunks.push({ start, end: e });

    return {
        chunks,
        text,
        references: env.references || {},
        clean: isCleanEnd(lines, s, e, last, depth),
    };
}

// Would a parse of the whole document also end a block before line `e`?
// Parsing [s, e) alone cuts off whatever runs into `e`, so require:
// - `e` is the end of the document, or
// - the line before `e` is blank (paragraphs, tables, quotes have ended),
//   no construct ran into the cut (unclosed fence, raw HTML, math: their
//   token reaches `e`), no raw HTML element is left open, and line `e`
//   can't continue a block across blank lines (indented code or list
//   content, a list item).
function isCleanEnd(lines, s, e, last, depth) {
    if (e >= lines.length) return true;
    if (depth !== 0) return false;
    if ((lines[e - 1] ?? '').trim() !== '') return false;
    if (/^\s/.test(lines[e]) || LIST_MARKER.test(lines[e])) return false;
    if (last && last.map[1] + s >= e
        && last.type !== 'bullet_list_open' && last.type !== 'ordered_list_open') return false;
    return true;
}

// Index of the last chunk starting at or before `line` (chunks sorted).
export function chunkIndexAt(chunks, line) {
    let lo = 0, hi = chunks.length;
    while (lo < hi) {
        const mid = (lo + hi) >> 1;
        if (chunks[mid].start <= line) lo = mid + 1; else hi = mid;
    }
    return Math.max(0, lo - 1);
}

// Re-parse after an edit. `chunks` are the chunks before the edit; `lines` is
// the document after it, in which lines [first, first + del) of the old one
// were replaced by `insCount` lines. Returns { i, j, region }: old chunks
// [i, j) are replaced by region.chunks, the chunks from j on are unchanged
// apart from moving by insCount - del lines.
export function parseEdit(md, chunks, lines, first, del, insCount) {
    const delta = insCount - del;
    // Start one chunk early: an edit at the start of a chunk can change how
    // the block before it ends (lazy continuation, setext underline, ...).
    const i = Math.max(0, chunkIndexAt(chunks, first) - 1);
    const s = chunks[i].start;
    // Front matter (from line 0 to its closing "---") must lie within the window.
    let fmEnd = 0;
    if (s === 0 && lines[0] === '---') {
        fmEnd = lines.length;
        for (let k = 1; k < lines.length; k++) {
            if (/^-{3,}\s*$/.test(lines[k])) { fmEnd = k + 1; break; }
        }
    }

    // First old chunk past the edit; the window ends where it now starts.
    // Widened (doubling) until it ends at a clean cut.
    let j = Math.max(i + 1, chunkIndexAt(chunks, first + del - 1) + 1);
    let step = 1;
    for (;;) {
        const e = j < chunks.length ? chunks[j].start + delta : lines.length;
        const region = e >= fmEnd ? parseRegion(md, lines, s, e) : null;
        if (region && region.clean) return { i, j, region };
        j = Math.min(chunks.length, j + step);
        step *= 2;
    }
}

// Chunks of the whole document.
export function splitChunks(md, lines) {
    return parseRegion(md, lines, 0, lines.length);
}
