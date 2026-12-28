# Batch Analysis

Open **Batch Analysis** from Home and select photos, recordings, or videos. You can review results by species or date, open individual files, and export a CSV. Photo tools include annotated exports and a fullscreen view.

## Reviewing photos

Open **Photo review** above the results, or open a photo and choose **Photo review** in its details. The same action is available when you open a photo from a group, burst or map. Search by species, file name or field note.

- Choose **Pending** to work through photos in order. Tap a numbered bird to review its crop. Switch to the whole photo for context. Clear **Include this bird** to exclude that box. Tap another candidate to correct just that bird. Use **Add Species** for birds the detector missed.
- Open **Compare candidates** to compare the crop with a different confirmed photo of the same species or an installed offline field guide. You can pinch to inspect each side. The guide is optional. The app does not upload the photos.
- Enter a field note and choose **Confirm** or **Confirm & next** to add your choices to **My species**. Each species counts once per photo. The album prefers an unflagged favorite for its cover, then image quality and recency. Session photos you already confirmed also appear here.
- Choose **Skip** to keep an unfinished review for later. Skipping leaves the original results, favorite and rejection flags intact. Open **Confirmed** or **Skipped** to revise a choice or **Return to pending**. Unconfirmed drafts stay out of **My species**.

A review only changes the local album. Your image files and earlier Sessions stay unchanged. The original suggestions remain available when you edit. Reanalyzing a confirmed photo with a different location preserves the selections, annotations and capture time and lists the new suggestions separately. Existing automatic grouping and the life list still work for unreviewed photos.

The results list flags a pending photo when any detected bird scores below the current batch threshold. This reminder leaves the existing score and grouping rules intact.

The CSV appends the review state and confirmed scientific names. Field notes stay on the device. A manual identification has no model score.

## Choosing a scan

When a batch contains a long recording or video, choose a scan for this import. The choice does not change the next import.

- **Quick scan** spreads up to 40 audio windows and 15 video frames across each file. The first and last audio windows are included. For a long recording this leaves gaps, so a brief call may be missed.
- **Detailed scan** advances the audio window by one second and samples one video frame per second. It takes more time and battery. Use the separate frame-by-frame labeling tool for finer visual review.

Both scans use the same model settings. With the current three-second audio window, recordings up to 42 seconds use the same window positions in either mode. The app reads long recordings in blocks. Compressed media can also require temporary storage for decoded audio.

## Reviewing a video

**Seen** lists candidates from the sampled frames. **Heard** lists candidates from the sound track. A species can appear in both lists with different times and scores. Tap a time to play the source clip. For a candidate in the final second, playback begins one second before the end. Visual times are approximate sample positions and audio times mark the start of a window. A nearby animal outside the frame can produce a call.

The album and life list retain one leading candidate per video. A visual candidate takes precedence when present. Different frames of one bird can produce different names, so review the alternatives in the detail view before counting a species.

Previously saved videos keep their existing results. When a source or timestamp was never recorded, the app leaves it unspecified. The CSV retains its original columns and adds the scan method, separate visual and audio evidence, and the leading candidate’s source. Each entry includes the scientific name, time in milliseconds, and score.
