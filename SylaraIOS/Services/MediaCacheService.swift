// Intentionally empty.
//
// This file used to hold `MediaCacheService`, which transcoded media-library
// songs into local ALAC copies so they could be seeked exactly. The copies are no
// longer needed: `AudioPlayerService` now builds its asset with
// `AVURLAssetPreferPreciseDurationAndTimingKey`, which is what makes time-based
// random access exact, so library items play directly with no preparation step
// and no disk usage. See the commit history for the removed implementation.
