"""The public privacy policy page for the App Store listing (no session, no account data).

Served under /v1/ because the host's Caddy config proxies only /v1/*, /mcp and a few fixed paths to this app.
Keep it in step with the App Privacy answers in App Store Connect and with the app's own privacy wording.
"""
from fastapi.responses import HTMLResponse

UPDATED = 'December 29, 2026'

PAGE = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>Recap Privacy Policy</title>
<style>
:root {{ color-scheme: light dark; }}
body {{ font: 17px/1.5 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; max-width: 680px;
       margin: 0 auto; padding: 24px 16px 64px; }}
h1 {{ font-size: 28px; margin-bottom: 4px; }}
h2 {{ font-size: 20px; margin-top: 32px; }}
.updated {{ opacity: .6; margin-top: 0; }}
</style>
</head>
<body>
<h1>Recap Privacy Policy</h1>
<p class="updated">Last updated {UPDATED}</p>

<p>Recap records your conversations, transcribes them and writes short recaps of them. This policy
explains what Recap collects, where it goes and what you control. Recap has no ads, does not track you across
apps or websites, and never sells your data.</p>

<h2>On your iPhone</h2>
<p>You can use Recap without an account by choosing Use Without an Account at sign-in. On supported iPhones, Recap can
transcribe recordings and write recaps on the phone. Your recordings, transcripts, recaps, people, places and
voice profiles are stored in Recap on your iPhone. Only record conversations when you have permission to do so.</p>
<p>On-Device Only keeps transcription and AI processing on your iPhone. It does not change your backup, sharing
or Recap in Claude settings, and it does not stop Sentry crash reporting.</p>

<h2>Server processing and AI providers</h2>
<p>If you use a Recap server for transcription or voice matching, recordings are sent to your chosen server.
The server stores processing audio encrypted at rest and can read it to do the work. This is separate from
the encrypted backups described below. If cloud transcription is enabled on the server, it can send audio
through OpenRouter to a speech model provider. If you choose cloud transcription on your iPhone, it sends audio
through OpenRouter. If you use cloud dictation in Ask, the short recording goes to the dictation service you choose.</p>
<p>You choose whether to use cloud AI and which provider to use in Settings. For provider features you set up
with your own API key, Recap uses that key to make requests. If you enable server-written recaps, your chosen
Recap server receives the request and the provider key in an encrypted job so it can make the request on your
behalf. If you enable OpenRouter as a backup, requests can go through it to a model provider.</p>
<p>To write recaps and answer your questions in Ask, Recap can send transcripts and your questions to the AI
provider you choose, such as Anthropic (Claude) or OpenAI. Selected context can include the names and
relationships of people in the conversation, the title and attendees of a matching calendar event, and the name
you gave a place, not its coordinates. A photo you attach to a question in Ask is sent with that question. With
Let AI See Photos turned on, up to six photos you took during a conversation can be sent when its recap is
written, downscaled and without their location or other metadata. OpenRouter and the providers handle what they
receive under their own privacy terms.</p>

<h2>Contacts, Calendar, Reminders, Photos, Health and Location</h2>
<p>These features are optional. Recap waits for you to grant access where iOS requires permission.</p>
<ul>
<li><strong>Contacts</strong> helps Recap spell names correctly and know who people are. Recap may ask for
Contacts access automatically, including after you skip account setup. It does not read your contacts unless
you grant access. Matching happens on your iPhone. Only the name, nickname and relationship of people already
in a conversation go to your AI provider.
Phone numbers, email addresses and your contact list never leave your iPhone.</li>
<li><strong>Calendar</strong> helps mark where meetings start and end. Event titles and attendee names can go to
your AI provider with that conversation.</li>
<li><strong>Reminders</strong> lets Recap add follow-ups to Reminders, avoid duplicates of reminders you already
have, and mark a follow-up done when you check it off.</li>
<li><strong>Photos</strong> lets Recap show the photos you took during a conversation in its recap. Recap
keeps references to these photos. Photos go to your AI provider for recap writing only with Let AI See Photos
turned on, or with an Ask question if you attach one yourself, as described above.</li>
<li><strong>Health</strong> lets Recap show when you woke up and went to sleep on each day's page. Recap reads only
sleep, on your iPhone, and sleep times never leave it.</li>
<li><strong>Location</strong> lets Recap follow your place recording rules and show where you went. Coordinates
stay on your iPhone and in your encrypted backups. To suggest a name for a new place, Recap sends that place's
location to Apple.</li>
</ul>

<h2>Your account and backups</h2>
<p>If you set up an account, you sign in with Apple or a passkey. Recap's server keeps your account identifier
and your backups. Backups are encrypted on your iPhone with a key the server does not have, so the server cannot
read them. Recordings can also be kept in your own iCloud or storage, encrypted the same way.</p>
<p>If you turn on Recap in Claude, the server keeps a readable copy of your transcripts and recaps so Claude can
answer from them. You can separately choose to include audio. If you share recaps with family members in Recap,
they can see what you share.</p>

<h2>Claude diagnostics</h2>
<p>Let Claude Request Diagnostics is separate from Recap in Claude. It is off unless you opt in, except that
the app owner's configured account can have it on by default. When it is on and Claude asks through your Recap
connector, your iPhone sends a diagnostics copy to your Recap server for that account to read. It can include
names, transcripts and recaps, but not audio or voice profiles. The copy expires 72 hours after it arrives.</p>

<h2>Crash reports</h2>
<p>When Recap crashes or hangs, it can send a report to Sentry with the stack trace, app version, device model,
iOS version and a random installation identifier, not your Recap account identifier. Recap strips request data
and does not attach screenshots or recordings. Exception messages can still contain app content.</p>

<h2>Deleting your data</h2>
<p>You can delete conversations, people and places in Recap at any time. You can request account deletion in
Settings. When account deletion completes, Recap removes your data from active server storage. Encrypted backups
can hold earlier copies until they expire. Recap's server restore process reapplies recorded account deletions
before reopening the service.</p>
<p>Deleting the app removes its local data from your iPhone. It does not delete your account, cloud copies or
copies you have already shared.</p>

<h2>Children</h2>
<p>Recap is not directed to children under 13.</p>

<h2>Contact</h2>
<p>For privacy questions, email <a href="mailto:support@kinglollipop.com">support@kinglollipop.com</a>.</p>

<h2>Changes</h2>
<p>When this policy changes, the date at the top of this page changes.</p>
</body>
</html>
"""


def register(app):
    @app.get('/v1/privacy')
    async def privacy():
        return HTMLResponse(PAGE, headers={'Cache-Control': 'public, max-age=3600'})
