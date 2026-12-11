# Google Gemini video in the Video tab

The **Google Gemini video** card generates clips with sound through Google's
**Gemini Omni Flash** (`gemini-omni-1.2-flash`) on the Gemini API, using your own
API key. It is the cloud fallback for when you have no video node ready and no
ElevenLabs plan with video access.

This is the only video option in the app that sends your request off the Mac and
costs money per clip. Everything below is about keeping that deliberate.

## Why Gemini Omni Flash and not Veo

The original request (issue #129) asked for Veo 3.1 Lite
(`veo-3.1-lite-generate-preview`). Google shut down the Veo 3.1 Preview models on
the Gemini API on **October 22, 2026**. On the Gemini API it names Gemini Omni 1.2
Flash as the replacement. Veo now runs only on Google's Gemini Enterprise Agent
Platform, which needs a Google Cloud project and OAuth rather than a Gemini API
key, so it is not offered here.

## Before you start

- A Gemini API key from [Google AI Studio](https://aistudio.google.com/apikey).
- **Paid-tier billing** on that key's project. Gemini Omni Flash has no free
  tier. A project without billing, or with no prepaid credit left, is refused,
  and the card says so.

## Cost

Google bills Gemini Omni Flash video by output tokens: $12 per million, at a fixed
number of tokens for each second of video. The card shows the estimate for your
settings, and a confirmation repeats it before **every** request. The clip prices
below are rounded up to the cent, as the card shows them.

| Resolution | Video tokens a second | About per second | 8 s clip | 15 s clip |
|---|---|---|---|---|
| 360p | 1,931 | $0.023 | $0.19 | $0.35 |
| 720p (default) | 5,792 | $0.07 | $0.56 | $1.05 |
| 1080p (upscaled) | 8,688 | $0.104 | $0.84 | $1.57 |
| 4K (upscaled) | 17,376 | $0.209 | $1.67 | $3.13 |

The prompt, any frames ($1.50 per million input tokens) and the model's short text
output add a little on top. After a clip finishes, its history entry shows the
video tokens Google reported. Prices are Google's as of December 2026; check
[Google's pricing page](https://ai.google.dev/gemini-api/docs/pricing) for
changes.

## Make a clip

1. In **Video → Google Gemini video**, paste your key and click **Save**. The key
   goes into the macOS Keychain. It is never written to the app's files, never put
   in a URL, and never included in an error message.
2. Turn on **Use Gemini Omni Flash for video**. Saving a key does not turn it on,
   and removing the key turns it off.
3. Describe the scene, the motion and the sound. Choose 16:9 or 9:16, a resolution,
   and 3 to 15 seconds.
4. Optionally add a **first frame**, and then a **last frame**. With both, Google
   allows 3 to 10 seconds. The card tells the model in plain words which image
   opens the clip and which ends it, which is how Google's guide says to do it.
5. Click **Generate video…** and confirm the estimate.

Generation usually takes a minute or more. Google sends nothing until the clip is
done, so the card shows elapsed time rather than progress. The finished MP4 is
saved to your video folder and appears under the card, in the Result player and in
Recents.

## When something goes wrong

- **The key, billing, model access, quota and safety blocks** each get their own
  message, with Google's own explanation attached. Nothing is retried
  automatically.
- **Stop waiting**, or a dropped connection, while Google is generating: the app
  cannot know whether Google finished and billed the clip. The card asks you to
  check your usage in Google AI Studio and to confirm you have done so before it
  sends another request.
- **The download fails after Google finished**: the result is kept. **Download
  again** fetches the same clip, from the generated file or from Google's stored
  copy, without generating or paying again. **Forget it** drops the saved result
  here; it does not touch Google's copy.

## What Google keeps

Requests are sent with `store: true`. Google's API needs that to return the video
as a file, and it is what makes **Download again** possible. Google keeps a stored
result for up to 55 days on the paid tier, and generated files for 48 hours. You
can review or delete stored results through the Gemini API. Google's
[usage terms](https://ai.google.dev/gemini-api/terms) apply to what you send. Google
watermarks generated videos with SynthID.

## How it connects

One `POST https://generativelanguage.googleapis.com/v1beta/interactions` request
with the key in the `x-goog-api-key` header. Then the app waits for the generated
file to become active and downloads it. The key is sent only to
`generativelanguage.googleapis.com`. If Google redirects the download to another
host, that request goes without the key, and the app checks the address it
connects to there.
