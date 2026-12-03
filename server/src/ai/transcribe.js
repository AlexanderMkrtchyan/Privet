import { loadGeminiApiKeys } from './gemini.js';

const RETRYABLE = new Set([500, 502, 503, 504]);
const MAX_ATTEMPTS = 3;
const MAX_AUDIO_BYTES = 12 * 1024 * 1024; // ~12 MiB inline limit with headroom

const TRANSCRIBE_PROMPT =
  'Transcribe the speech in this audio recording. ' +
  'Output only the spoken words in the original language (Russian, English, or whatever was spoken). ' +
  'No quotes, labels, or commentary. ' +
  'If there is truly no speech, reply with exactly: (no speech)';

/**
 * Speech-to-text via Gemini multimodal audio.
 * @param {{ bytes: Buffer | Uint8Array, mimeType?: string, apiKey?: string | null, model?: string | null }} opts
 * @returns {Promise<{ text: string, provider: string, model: string }>}
 */
export async function transcribeAudio(opts = {}) {
  const bytes = Buffer.isBuffer(opts.bytes)
    ? opts.bytes
    : Buffer.from(opts.bytes || []);
  if (!bytes.length) {
    throw Object.assign(new Error('Empty audio'), { status: 400 });
  }
  if (bytes.length > MAX_AUDIO_BYTES) {
    throw Object.assign(new Error('Audio too large to transcribe'), {
      status: 413,
    });
  }

  const mimeType = normalizeAudioMime(opts.mimeType);
  const override = opts.apiKey?.trim() || '';
  const keys = override ? [override] : loadGeminiApiKeys();
  if (keys.length === 0) {
    throw Object.assign(
      new Error(
        'Speech-to-text needs Gemini — set GEMINI_API_KEY on the server or paste a Gemini key in Profile',
      ),
      { status: 503 },
    );
  }

  // Prefer Flash over Flash-Lite for STT — lite often returns empty/(no speech)
  // on short desktop WAV clips.
  const model =
    opts.model?.trim() ||
    process.env.GEMINI_TRANSCRIBE_MODEL?.trim() ||
    'gemini-2.5-flash';

  const data = bytes.toString('base64');
  let lastError;

  for (const [i, apiKey] of keys.entries()) {
    for (let attempt = 1; attempt <= MAX_ATTEMPTS; attempt += 1) {
      try {
        const text = await callGeminiTranscribe({
          apiKey,
          model,
          mimeType,
          data,
        });
        return { text, provider: 'gemini', model };
      } catch (err) {
        lastError = err;
        const status = err.status ?? null;
        if (status === 429) break;
        if (!status || !RETRYABLE.has(status) || attempt === MAX_ATTEMPTS) {
          break;
        }
        await sleep(Math.min(2 ** attempt * 500, 8000));
      }
    }
    if (i < keys.length - 1 && lastError?.status === 429) continue;
  }

  throw lastError ?? new Error('Transcription failed');
}

async function callGeminiTranscribe({ apiKey, model, mimeType, data }) {
  const url = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(model)}:generateContent?key=${encodeURIComponent(apiKey)}`;
  const res = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      contents: [
        {
          role: 'user',
          parts: [
            { text: TRANSCRIBE_PROMPT },
            { inlineData: { mimeType, data } },
          ],
        },
      ],
      generationConfig: {
        temperature: 0,
        maxOutputTokens: 2048,
      },
    }),
  });

  const raw = await res.text();
  if (!res.ok) {
    const err = new Error(`Gemini ${res.status}: ${raw.slice(0, 280)}`);
    err.status = res.status;
    throw err;
  }

  let json;
  try {
    json = JSON.parse(raw);
  } catch {
    throw new Error('Gemini returned invalid JSON');
  }

  const candidate = json?.candidates?.[0];
  const parts = candidate?.content?.parts;
  let text = '';
  if (Array.isArray(parts)) {
    text = parts
      .filter((p) => p && !p.thought && typeof p.text === 'string')
      .map((p) => p.text)
      .join('')
      .trim();
    if (!text) {
      text = parts
        .filter((p) => p && typeof p.text === 'string')
        .map((p) => p.text)
        .join('')
        .trim();
    }
  }

  // Empty transcript is valid (silence / noise).
  return sanitizeTranscript(text);
}

function sanitizeTranscript(text) {
  let t = String(text || '').trim();
  // Models sometimes wrap the whole answer in quotes.
  if (
    (t.startsWith('"') && t.endsWith('"')) ||
    (t.startsWith('«') && t.endsWith('»'))
  ) {
    t = t.slice(1, -1).trim();
  }
  // Common "nothing said" phrasings → treat as empty.
  const lower = t.toLowerCase();
  if (
    lower === '(no speech)' ||
    lower === '[no speech]' ||
    lower === 'no speech' ||
    lower === '(silence)' ||
    lower === '[silence]' ||
    lower === 'n/a' ||
    lower === 'none'
  ) {
    return '';
  }
  return t;
}

function normalizeAudioMime(raw) {
  const mime = String(raw || '')
    .trim()
    .toLowerCase()
    .split(';')[0];
  switch (mime) {
    case 'audio/wav':
    case 'audio/x-wav':
    case 'audio/wave':
      return 'audio/wav';
    case 'audio/webm':
      return 'audio/webm';
    case 'audio/ogg':
    case 'audio/opus':
      return 'audio/ogg';
    case 'audio/mpeg':
    case 'audio/mp3':
      return 'audio/mp3';
    case 'audio/mp4':
    case 'audio/m4a':
    case 'audio/x-m4a':
      return 'audio/mp4';
    case 'audio/flac':
      return 'audio/flac';
    case 'audio/aac':
      return 'audio/aac';
    default:
      // Desktop records WAV; web records opus-in-webm.
      return mime.startsWith('audio/') ? mime : 'audio/wav';
  }
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
