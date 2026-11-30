// The request handling for job-status, with the Supabase client passed in, so
// handler_test.ts can run every path with fakes. index.ts wires it to the real
// client and Deno.serve.

/** The one thing the handler needs from a Supabase client. */
export interface RpcClient {
  rpc(fn: string, args?: Record<string, unknown>): PromiseLike<{ data: unknown; error: { message: string } | null }>;
}

export interface HandlerDeps {
  env(name: string): string | undefined;
  /** A service-role client for url + key. */
  makeClient(url: string, key: string): RpcClient;
  /** Where database errors are written for the logs (the customer sees a plain message). */
  logError?(message: string): void;
}

/** A status token: 16 random bytes as unpadded base64url (0135). */
export const TOKEN_PATTERN = /^[A-Za-z0-9_-]{22}$/;

export const NOT_FOUND_MESSAGE =
  'This link has expired or is no longer in use. Please contact the shop.';
export const UNAVAILABLE_MESSAGE = "We couldn't load your job just now. Please try again in a minute.";

const headers = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'GET, OPTIONS',
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Content-Type-Options': 'nosniff',
};

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), { status, headers: { ...headers, 'Content-Type': 'application/json' } });
}

export function createHandler(deps: HandlerDeps): (req: Request) => Promise<Response> {
  const logError = deps.logError ?? ((message: string) => console.error(message));

  return async (req) => {
    if (req.method === 'OPTIONS') return new Response('ok', { headers });
    if (req.method !== 'GET') return json({ error: 'Method not allowed' }, 405);

    // A malformed, unknown, expired or switched-off link all answer the same,
    // so the answer says nothing about which tokens exist.
    const token = new URL(req.url).searchParams.get('t') ?? '';
    if (!TOKEN_PATTERN.test(token)) return json({ error: NOT_FOUND_MESSAGE }, 404);

    const supabaseUrl = deps.env('SUPABASE_URL');
    const serviceRoleKey = deps.env('SUPABASE_SERVICE_ROLE_KEY');
    if (!supabaseUrl || !serviceRoleKey) {
      logError('job-status: missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY');
      return json({ error: UNAVAILABLE_MESSAGE }, 500);
    }

    const { data, error } = await deps.makeClient(supabaseUrl, serviceRoleKey)
      .rpc('job_status_for_link', { p_token: token });
    if (error) {
      logError(`job-status: job_status_for_link failed: ${error.message}`);
      return json({ error: UNAVAILABLE_MESSAGE }, 500);
    }
    if (data === null || data === undefined) return json({ error: NOT_FOUND_MESSAGE }, 404);
    return json({ job: data }, 200);
  };
}
