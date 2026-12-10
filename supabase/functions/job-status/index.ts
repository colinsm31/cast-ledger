// job-status — what a customer's job status link shows (AceStock, Phase 6B).
//
// The ready message carries <shop web address>/status/<token> (0135). That page
// is part of the web app and needs no sign-in; it asks this function for the
// job. The function is open to anyone (verify_jwt = false) and looks the token
// up with the service role (job_status_for_link, which no signed-in user or
// visitor can call), so signed-out visitors still can't call any owner-rights
// database function. It answers only first name, job number, racquet, status,
// setup, price and balance due, and the shop's name and address.
//
// Request:  GET ?t=<token>
// Response: 200 { job } | 404 { error } (malformed, unknown, expired or links
//           switched off — all the same) | 500 { error }

import { createClient } from 'jsr:@supabase/supabase-js@2.118.0';
import { createHandler } from './handler.ts';

Deno.serve(
  createHandler({
    env: (name) => Deno.env.get(name),
    makeClient: (url, key) => createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } }),
  }),
);
