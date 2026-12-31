# Your first recap: troubleshooting

[Back to setup](SETUP.md#iphone-first-quickstart)

## Start with a text transcript

A text import lets you try recaps without waiting for speech transcription. Save this example as a text file:

> Nora: Let's plan a neighborhood picnic. We can bring sandwiches, fruit and water. I will check the weather and choose a sheltered spot.
> Kai: I'll bring a blanket and ask whether the park has a picnic table. Let's meet on Saturday afternoon and decide the exact time tomorrow.

On Home, tap **⋯** → **Import Recording or Transcript…** → **Add a File**. Tap **Browse** if the file isn't in **Recents**. Or copy the example and tap **Paste** in Recap. Check the date under **When was this?**, then tap **Add**. Tap **Done**, go back from **Imports**, and close **Settings** to find the conversation on Home.

## I see a transcript but no recap

1. Go to **Settings** → **Privacy & Data** and check that **On-Device Only** is on. On a new installation with no saved AI keys, account, server choice or earlier setup, it turns on by itself when Apple's model is available. Transcripts and recaps are made on the iPhone; backup, sharing and Recap in Claude keep their own settings. The on-device language model for recaps is separate from the Apple speech transcription option.
2. Check that your iPhone supports Apple's on-device language model and that it is ready. If **On-Device Only** turned on by itself, conversations of any age get a recap. If you turned it on yourself, choose one from the last two days. Keep Recap open, then look at the existing conversation again.
3. If your device cannot run the model, you can [use a model on your computer](SETUP.md#optional-use-a-model-on-your-computer) or use your own cloud AI account. For cloud AI, turn off **On-Device Only**, add your provider key in **Settings** → **AI** → **Add Account**, and select a model from that provider under **First Recap**. If you only have an OpenAI or Gemini key, also select a model from that provider under **Improve With**. Day and week summaries and Ask use that choice by default.

## Recap is waiting for my computer

Make sure the computer is awake, the model server is running, and the iPhone can reach it. Reopen Recap to try the waiting job, or go to **Settings** → **AI** → **Your Own Model** → **Change Model** to check the address again. Recap keeps the transcript and does not switch to a paid or hosted model. If you see a context-limit message, choose a model with a larger context window.

## Audio has no transcript

Open **Settings** → **Transcription** and choose **On iPhone**. Check the **Now** line. If Parakeet shows **Waiting for Wi-Fi**, connect to Wi-Fi. If its download failed or is incomplete, check free storage and tap the download icon beside **Parakeet**. You can also choose **Apple** under **On iPhone**. Apple speech support depends on your device and language.

## My pendant won't connect

Turn on Bluetooth and allow Recap access in iPhone Settings, then open **Settings** → **Pendant** → **Pair Pendant**. You can import a file instead while you troubleshoot.

## Still stuck?

Check the existing import before adding it again. Keep the original file and don't delete the app while troubleshooting. Follow [report a problem](GITHUB.md#7-report-a-problem-or-ask-a-question), including your iPhone and iOS version, what you tried, and whether the import, transcript and recap appeared. Leave out recordings, transcripts, keys and recovery codes.
