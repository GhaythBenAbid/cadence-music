# Trip Mix (iPhone prototype)

Trip Mix fits playable songs from your Cadence library to the estimated time for a walk. In the iPhone app, open **Library → Trip Mix**, choose two places, and find the walking route. Use the estimated time to build and preview a mix, then explicitly start playback.

## What this version does

- Looks up places and calculates a walking route using Apple MapKit. Place searches start when submitted, not on each keystroke. The app does not request access to your current location.
- Shows the route estimate and a proposed queue with the time difference. Travel times are estimates; a queue can finish before or after arrival.
- Works with available tracks and known durations from the active Cadence session. It does not fetch or infer Spotify listening history, require a Google or Spotify account, or synchronise playback with location or directions.
- Uses the existing Cadence audio player after the user starts the mix. Tracks already bought, downloaded, or otherwise authorized through the user's existing library are the audio source.

Mapping requests send the entered places to Apple. Music selection stays in Cadence and does not send your music library to the maps service.

## Manual iPhone checks

1. Enter and submit a start and destination in a city with Apple walking directions. Choose the intended result for each; check that switching a place invalidates the old route and mix.
2. Calculate the route. Check that the walking line, distance, and estimated duration are readable and that a missing route can be retried.
3. Build a mix in a Cadence session with several playable songs and known durations. Check for unique songs, a sensible total, and a clear time difference. Check empty-library and map-service-unavailable states.
4. Start the mix and verify queue order and background playback on the iPhone. Confirm no playback begins on search, route calculation, or preview.
5. Confirm the route and mix are not carried across sign-out or a switch to another server account.

## Spotify is a separate integration

Spotify Premium alone does not authorize a public integration. Do not use scraping or unofficial playback. Confirm that the specific playlist-duration workflow is covered by [Spotify's current developer policy](https://developer.spotify.com/policy) and approved access before adding Spotify account authorization or playlist writes. Cadence's existing Aurral playlist import remains separate from Trip Mix.
