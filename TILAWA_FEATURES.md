# Recitation following (Tilawa)

Follows the user's recitation on the Mushaf pages with Tilawa's lite model, on the device.

## Model and data

- Model: `tilawa-v2-lite-c16-l128-int8@1` (24,684,101 bytes), downloaded from tilawa.dev on first use, after the
  user agrees. Not bundled.
  - The size is checked after download. A partial download goes to `model.onnx.part` and is renamed when complete.
  - Stored in the app support directory under `tilawa/`. On Linux, `~/.local/share/tilawa-spike/` is used instead
    when it exists.
- Model settings: `assets/tilawa/lite-manifest.json`, taken from the model registry in `@tilawa/core` 2.0.1.
- Expected phonemes: `assets/tilawa/phonemes-v3.txt`, the `p` field of Tilawa's `ref-v3.json`, one ayah per line
  (6,236 lines). `|` separates words.
- Inference: `flutter_onnxruntime`, 2 threads.

## Audio → phonemes (`lib/tilawa/fbank.dart`, `lib/tilawa/listener.dart`)

- Microphone: 16 kHz mono PCM16 (`record`). A chunk can end in the middle of a sample; the odd byte is carried over.
- Fbank: a port of `@tilawa/core`'s `runtime/fbank.ts`, giving bit-identical output to upstream (checked on real
  recitation).
- The model runs on windows of 45 fbank frames, advancing 32 at a time. Its streaming state is carried between
  windows.
- Greedy CTC decode of `log_probs`: a run of the same token counts once, the blank (id 0) separates repeats, and a run
  continues across window boundaries.
- The word-boundary token (`|`) and the foreign-sound token (`~`) are dropped before following.

## Reference (`Reference` in `lib/tilawa/follower.dart`)

- The whole Quran as one phoneme sequence, with the ayah and word index of every phoneme.
- A basmala (from 1:1) is inserted before every surah except Al-Fatihah and At-Tawbah, marked as basmala.
- `ayahStart[a]` is where ayah `a` starts, including the basmala before it.
- 5-phoneme index for the search.

## Following (`WordFollower` in `lib/tilawa/follower.dart`)

- **Search (only until the first lock):** after at least 12 phonemes, look for the last 28 phonemes in the whole
  Quran.
  - Each 5-phoneme run in them votes for an alignment, in buckets of 16 phonemes. Runs that occur more than 2,000
    times are ignored.
  - The 30 most-voted buckets are checked with the edit-distance match.
  - It locks if the best cost is ≤ 0.35 per phoneme.
  - Matches within 0.08 of the best count as ties; the one closest to the hint ayah (the page being read) wins.
  - The words matched at lock count as recited.
- **After locking, the whole Quran is never searched again.** Reciting 1:1 and then 2:10 stays on 1:1.
- **Following:** the last 28 phonemes are matched in a window from 2 ayahs back to 2 ayahs ahead of the current ayah.
  This allows jumping back up to 2 ayahs or skipping 1 ayah. It moves if the cost is ≤ 0.45 per phoneme.
- **Jumps:** if that fails, the last 14 phonemes alone are matched in the same window. It moves if their cost is
  ≤ 0.3. Only the words matched by those phonemes count as recited.
- **Edit-distance match:** all heard phonemes must align to some stretch of the window, which may start anywhere in
  it. Costs:
  - same phoneme 0; short vs long vowel (`a/A`, `i/I`, `u/U`) 0.3; other substitution 1
  - extra heard phoneme 1
  - missed expected phoneme: 1, short vowel 0.5, basmala 0.02 (the basmala between surahs is optional)
  - Ties go to the end closest to the expected position.
- **Stuck:** after 10 phonemes heard without moving, the next word (skipping any basmala) is revealed and marked as
  a hint. This happens once per position; moving resets it.
- `revealed` and `hinted` hold word keys (`ayah * 1000 + word`, Tilawa word indices).

## Session (`Recitation` in `lib/tilawa/recitation.dart`)

- Status: `idle` → (`downloading`) → `loading` (first time only) → `searching` → `following` → `idle`.
- Audio batches are processed one at a time, in order; audio that arrives meanwhile is processed together in the
  next batch.
- Listeners are notified only when what's shown changes (position, revealed or hinted words, status).
- An error stops the session and is kept in `error` until the next session starts.
- `startSamples` plays samples through the session in real time, 100 ms at a time, as if from the microphone.
- How a word is shown (`wordDisplay`, using the app's word index):
  - not reciting: normal
  - the current word: current, or hint if it was hinted
  - a hinted word: hint (red)
  - with hide words off: normal
  - with hide words on: normal if recited, or if it comes before where the reciter was first found; otherwise hidden
- 37:130: Tilawa splits `إِلْ يَاسِينَ` into two words (2 and 3); the app's text has one (2). App word 2 matches either
  of Tilawa's words 2 and 3, and later words are offset by one.
- `pageForWord(ayah, word)`: the page index of a word, including the later page of an ayah that runs across two
  pages.

## Reader (`lib/pages/main_page.dart`, `lib/widgets/read_quran.dart`)

- **Mic button**, first in the app bar:
  - starts and stops recitation
  - asks to download the model if it's missing, then shows a progress dialog
  - shows a spinner while downloading or loading
  - amber while searching, red while following
- **Eye button**, shown only while reciting: toggles hide words.
- The search's hint ayah is the first ayah of the page being read.
- **Word styles while reciting**, merged over the existing marked-word and mutashabiha styles:
  - current word: primary-container highlight
  - hint: red text on a red background
  - hidden: transparent text and background, so the word keeps its width and lines don't reflow
- Ayah markers and surah headers are never hidden.
- **Page turning:** the page turns when the current word is on another page. In landscape it only turns when the word
  is outside the visible pair of pages.
- Recitation stops when the app is paused (backgrounded) and when the main page is disposed.
- **Errors:** a snackbar shows why recitation stopped, once per error.
- **Android permissions:** `RECORD_AUDIO` and `INTERNET`. `android/app/proguard-rules.pro` keeps `ai.onnxruntime.**`.
