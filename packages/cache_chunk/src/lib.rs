//! Cache's passage chunker, one implementation for the library builder (server/builder) and the core (cs_pdf_chunk).
//!
//! Pure Rust and std only: no PDF engine, no I/O.
//!
//! - [`chunk`] takes a document's [`Element`]s in reading order (what the builder's layout step produces) and returns
//!   [`Piece`]s with 0-based page numbers.
//! - [`chunk_with_page_boundaries`] takes the same elements and keeps each piece on a single PDF page for the library pack.
//! - [`chunk_pages`] / [`chunk_pages_with_headings`] take plain page text (what a PDF viewer gives on a device, usually
//!   without headings) and return [`PdfPiece`]s with the printed page label, the 1-based PDF page and the page the piece
//!   ends on when it crosses a page break.
//!
//! Each chunking mode records its own version so existing indexes and packs can identify the rules that produced them.

mod chunk;
mod pages;
pub mod text;

pub use chunk::{
    chunk, chunk_with_page_boundaries, Piece, CHUNKER_VERSION, MAX_SENTENCE_WORDS, MAX_WORDS, MIN_WORDS, OVERLAP_SENTENCES,
    OVERLAP_WORDS, PAGE_BOUNDED_CHUNKER_VERSION, SMALL_PIECE_WORDS, TAIL_WORDS, TARGET_WORDS,
};
pub use pages::{chunk_pages, chunk_pages_with_headings, PageHeading, PageInput, PagesChunked, PdfPiece};

/// A heading or paragraph in reading order, with the PDF page (0-based) it starts on.
#[derive(Debug, Clone, PartialEq)]
pub enum Element {
    Heading { level: u8, text: String, page: usize },
    /// `aside` marks a paragraph that was moved to the end of its page (a pull-quote, epigraph, caption or note); the
    /// chunker keeps it from interrupting a sentence that runs on to the next page.
    Para { text: String, page: usize, bullet: bool, aside: bool },
}
