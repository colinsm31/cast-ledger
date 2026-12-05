// deno test supabase/functions — the request handling, every path, with a fake
// Supabase client (no network, no database).
import { assertEquals } from 'jsr:@std/assert@1.0.19';
import { createHandler, type HandlerDeps, NOT_FOUND_MESSAGE, UNAVAILABLE_MESSAGE } from './handler.ts';

const TOKEN = 'AbCdEfGhIjKlMnOpQrSt_-';
const CONFIG: Record<string, string> = { SUPABASE_URL: 'http://db.test', SUPABASE_SERVICE_ROLE_KEY: 'service' };
type Answer = { data: unknown; error: { message: string } | null };

function setup(options: { env?: Record<string, string>; answer?: Answer } = {}) {
  const calls: { key: string; fn: string; args?: Record<string, unknown> }[] = [];
  const logged: string[] = [];
  const deps: HandlerDeps = {
    env: (name) => (options.env ?? CONFIG)[name],
    makeClient: (_url, key) => ({
      rpc: (fn, args) => {
        calls.push({ key, fn, args });
        return Promise.resolve(options.answer ?? { data: { job_number: 'J7' }, error: null });
      },
    }),
    logError: (message) => logged.push(message),
  };
  return { handler: createHandler(deps), calls, logged };
}

const get = (query: string, method = 'GET') => new Request(`http://fn.test/job-status${query}`, { method });

Deno.test('a known token answers the job, looked up with the service role', async () => {
  const { handler, calls } = setup();
  const res = await handler(get(`?t=${TOKEN}`));
  assertEquals(res.status, 200);
  assertEquals(await res.json(), { job: { job_number: 'J7' } });
  assertEquals(calls, [{ key: 'service', fn: 'job_status_for_link', args: { p_token: TOKEN } }]);
  assertEquals(res.headers.get('Cache-Control'), 'no-store');
  assertEquals(res.headers.get('Referrer-Policy'), 'no-referrer');
});

Deno.test('an unknown, expired or switched-off link is not found', async () => {
  const { handler } = setup({ answer: { data: null, error: null } });
  const res = await handler(get(`?t=${TOKEN}`));
  assertEquals(res.status, 404);
  assertEquals(await res.json(), { error: NOT_FOUND_MESSAGE });
});

Deno.test('a malformed or missing token answers the same, without asking the database', async () => {
  for (const query of ['', '?t=', '?t=short', `?t=${TOKEN}x`, '?t=AbCdEfGhIjKlMnOpQrSt%2B%2F']) {
    const { handler, calls } = setup();
    const res = await handler(get(query));
    assertEquals(res.status, 404, query);
    assertEquals(await res.json(), { error: NOT_FOUND_MESSAGE });
    assertEquals(calls.length, 0, query);
  }
});

Deno.test('a database error is logged and the customer sees a plain message', async () => {
  const { handler, logged } = setup({ answer: { data: null, error: { message: 'boom' } } });
  const res = await handler(get(`?t=${TOKEN}`));
  assertEquals(res.status, 500);
  assertEquals(await res.json(), { error: UNAVAILABLE_MESSAGE });
  assertEquals(logged, ['job-status: job_status_for_link failed: boom']);
});

Deno.test('missing configuration', async () => {
  const { handler, logged } = setup({ env: {} });
  const res = await handler(get(`?t=${TOKEN}`));
  assertEquals(res.status, 500);
  assertEquals(logged.length, 1);
});

Deno.test('preflight and other methods', async () => {
  const { handler } = setup();
  assertEquals((await handler(get('', 'OPTIONS'))).status, 200);
  assertEquals((await handler(get(`?t=${TOKEN}`, 'POST'))).status, 405);
});
