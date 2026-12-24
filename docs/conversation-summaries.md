# Private conversation summaries and questions

In an open group, choose **Conversation options → Summarize conversation**.
Select the last number of messages, hours, days, or the whole available
conversation. Presets and a custom positive number are supported. Choose
Brief, Standard, or Detailed and Polish or English, then generate.

In a group, direct chat or merged conversation, choose **Ask about
conversation** in the conversation menu. Select the latest N messages (500 by
default) or the whole available history. Follow-ups keep the range and read
current history. The worker receives the latest question and up to four
previous questions with their answers (each cut to 1,500 characters) for
context. The model must check facts in the messages again. The follow-up thread
is visible while its sheet is open. Choose **New thread** to pick another
range.

Merged conversations also support summaries. One selection spans the
currently available linked chats in merged timeline order. The sheet and
result show how many linked chats the selection covers. A change in which
chats belong to the conversation invalidates the open request.

**Catch up** tells what happened since the messages were last read, in
ordinary and merged conversations. It is offered under the "N unread messages"
divider and in the long-press or right-click menu of an inbox row, for at least 25
unread readable messages of other people (or three with 2,500 characters
together, transcripts included), never in a disappearing chat and only when
the worker supports it. The range starts at the read position at the moment
the chat, or the menu entry, is opened; the open chat moving its read marker
does not change it. From the inbox the chat stays closed and unread unless
**Mark as read** in the sheet is chosen. The tap starts the request at once.
What others want from the user comes first, then decisions, dates and the
rest; a line opens the message it comes from. A finished result is kept in memory until the
next one, so reopening the same range costs nothing.

The result is selectable and can be copied. It is never posted to the group.
Changing the range starts a new explicit request. Closing or stopping the
sheet cancels the operation; a provider request already started may still
incur a charge. Locking the app invalidates access to the sheet and cancels
its active operation.

## Model and prompt

The worker uses [GPT-6 Luna](https://openrouter.ai/openai/gpt-6-luna) through
OpenRouter for every summary length (since 2026-11-26; Nemotron 3.5 Lightning
invented facts in answers and Gemini 3.1 Flash Lite missed facts in detailed
summaries in a judged comparison). It caps provider rates at $0.10 per million
input and $0.50 per million output tokens; its 1M-token context covers the
whole source limit. Provider routing requires zero data retention and no data
collection; reasoning is off and no temperature is sent, because the model's
ZDR endpoint refuses it.

Questions use [DeepSeek V4.1
Flash](https://openrouter.ai/deepseek/deepseek-v4.1-flash) with low reasoning
since 2026-12-24, capped at $0.15 per million input and $0.60 per million
output tokens under the same retention rules. In an evaluation of 30 questions
the old setup (100 messages, no information about who asks) answered 10
correctly; 500 messages with the requester marked, reply quotes and local times
answered all 30. Neither model has tools or browsing access.

Catch up uses the same model, reasoning, price caps and single paid request as
a question, and the ground rules of every prompt. The model returns JSON lines
with references. A reference is the position of a message in the uploaded
list; event and room IDs are never uploaded or shown to the model. The
worker drops references that do not exist or name a message that was already
read or is the user's own, and lines without any other reference. The device
checks them again and alone knows which event a position is. An answer that is
not the requested JSON fails without a second request.

The app marks messages written by the requesting account, by sender ID and
never by name, so that "me" in a question and "you" in a result are correct.
A reply carries the sender and the first 200 characters of the message that it
answers, unless that message is hidden, deleted, protected, disappearing or not
loaded. Times are sent with the local UTC offset at each message.

The prompt treats message bodies, speaker names and transcripts as untrusted
data. It distinguishes proposals from decisions, preserves disagreements and
unanswered questions, and lists owners or deadlines only when explicitly
stated. It cannot inspect linked pages or unseen attachments. Brief output
targets 100–180 words, Standard 250–450, and Detailed 600–1000 when the source
warrants that length. Output is capped at 1,200 / 2,500 / 5,000 tokens. An
answer is capped at 4,000 tokens including the model's reasoning, follows the
language of the question, and uses dates or names when they help explain the
evidence.

## History and privacy

The client reads a separate Matrix timeline, retaining existing SDK
decryption. It sends no read receipts, typing signals or conversation events.
Edits replace original text; reply fallbacks do not duplicate quoted content.
Deleted, hidden, protected and unavailable encrypted content is excluded.
Disappearing conversations are refused. Existing completed private
transcripts may be included; summarization never requests a transcription or
downloads attachment contents.

A catch-up reads each linked chat back to its own read position, at most 2,000
new messages per chat, and up to ten already read messages as marked context.
When one chat is longer or cannot be loaded that far, all start at the same
later moment and the result is marked partial. A linked chat with new messages
that has no known read position or cannot be loaded at all is left out, and
the partial result says how many there are.

“Whole conversation” means history available to this account, including
pagination. A bridge may not have imported earlier messages. Results disclose
content omissions. For a question, and for a summary of the whole conversation,
a pagination failure, stalled history or the size limit leaves out the oldest
messages: the result is marked partial and says from which date it reads. For
every other summary range it refuses the request instead of shortening it.
Last-N selection counts unavailable original messages in their original
positions.

The provider receives readable message text, timestamps, speaker labels, short
reply quotes, coverage information, the explicitly submitted questions and the
earlier answers in that thread. Room, event
and account identifiers stay outside the model input. The OpenRouter key
stays in the worker's private credentials.

The Matrix timeline in the existing encrypted store is the source of truth.
The app creates no additional history index. Source batches and results
travel through the existing verified encrypted private journal and encrypted
local stores. Question text is in the temporary, digest-checked batch. The
worker removes working source copies after a terminal result and expires
abandoned batches. Published encrypted events and backups follow the current
journal retention policy.

The client limits collected source to 350 KB, 10,000 readable messages and 200
history pages of 250 events. The transport independently validates a 400 KB
source ceiling, ordered UTF-8 chunks and a SHA-256 digest. The worker sends one
paid request per job with an estimated ceiling below $0.12. After an uncertain
response or a restart during a paid attempt, the job becomes unknown and is
never automatically billed again.

## Availability and acceptance

The client requires a fresh authenticated worker heartbeat advertising
`summary: ready` and `summaryVersion: 1`. Questions also require
`summaryQuestions: 1`. The app checks these capabilities before collecting
or uploading history. See [worker configuration](../server/worker/README.md).

Offline unit and widget tests cover history ranges, cancellation, journal
transport, prompt/request construction, privacy gates, provider failures and
worker recovery. They use fictional data and mocked provider responses.
Paid provider acceptance, real-account history and device acceptance require
separate explicit execution; they are not established by these tests.

Local verification on 3 November 2026: 75 new summary tests passed, the
application and worker analysis reported no errors or warnings, 250 core
tests and the personal storage/privacy checks passed, and the existing
401-test Notion presentation/golden harness passed without updating goldens.
Ten fictional summary screenshots were reviewed, including desktop, phone,
keyboard inset and 320 px / 200% text. The broader worker run still lacks the
native vodozemac library for an older round-crypto fixture; this is not a
passing result for that fixture.
