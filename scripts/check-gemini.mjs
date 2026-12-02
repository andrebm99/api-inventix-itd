import 'dotenv/config';
import { GoogleGenAI } from '@google/genai';

const apiKey = process.env.GEMINI_API_KEY?.trim();
const model = process.env.GEMINI_MODEL?.trim() || 'gemini-3.5-flash-lite';
const timeout = Number(process.env.GEMINI_TIMEOUT_MS || 15_000);

if (!apiKey) {
  throw new Error('GEMINI_API_KEY no está configurada en .env');
}

const client = new GoogleGenAI({ apiKey });
const startedAt = Date.now();
const interaction = await client.interactions.create(
  {
    model,
    store: false,
    automatic_continuation: false,
    input: 'Responde únicamente con la palabra OK.',
    generation_config: { temperature: 0, max_output_tokens: 10 },
  },
  { timeout_ms: timeout },
);

if (!interaction.output_text?.trim()) {
  throw new Error('Gemini respondió sin contenido de texto');
}

console.log('✓ Conexión real con Gemini verificada');
console.log(`✓ Modelo: ${model}`);
console.log(`✓ Latencia: ${Date.now() - startedAt} ms`);
