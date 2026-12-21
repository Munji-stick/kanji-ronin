// Kanji Ronin: verify a Google Play purchase and record it so is_premium() says yes.
// Needs the secret GOOGLE_PLAY_SA = the JSON key of a Google Cloud service account that has
// "View financial data" + "Manage orders and subscriptions" access in Play Console (Users and permissions).
import { createClient } from 'npm:@supabase/supabase-js@2';

const PKG = 'com.munjistick.kanjironin';
const PRODUCTS: Record<string, 'subs' | 'inapp'> = { kr_premium: 'subs', kr_lifetime: 'inapp' };
const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, 'Content-Type': 'application/json' } });
const b64u = (b: ArrayBuffer | Uint8Array | string) => {
  const u = typeof b === 'string' ? new TextEncoder().encode(b) : new Uint8Array(b as ArrayBuffer);
  let s = ''; u.forEach((c) => (s += String.fromCharCode(c)));
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
};

let cached: { tok: string; exp: number } | null = null;
async function googleToken(): Promise<string> {
  if (cached && cached.exp > Date.now() + 60_000) return cached.tok;
  const sa = JSON.parse(Deno.env.get('GOOGLE_PLAY_SA') || '{}');
  if (!sa.client_email || !sa.private_key) throw new Error('not_configured');
  const now = Math.floor(Date.now() / 1000);
  const head = b64u(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const body = b64u(JSON.stringify({ iss: sa.client_email, scope: 'https://www.googleapis.com/auth/androidpublisher', aud: 'https://oauth2.googleapis.com/token', iat: now, exp: now + 3600 }));
  const der = Uint8Array.from(atob(sa.private_key.replace(/-----[^-]+-----|\s/g, '')), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey('pkcs8', der, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['sign']);
  const sig = b64u(await crypto.subtle.sign('RSASSA-PKCS1-v1_5', key, new TextEncoder().encode(head + '.' + body)));
  const r = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion: `${head}.${body}.${sig}` }),
  });
  const j = await r.json();
  if (!j.access_token) throw new Error('google_auth');
  cached = { tok: j.access_token, exp: Date.now() + (j.expires_in || 3600) * 1000 };
  return cached.tok;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return json({ message: 'Method not allowed' }, 405);
  const jwt = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
  const { data: u } = await admin.auth.getUser(jwt);
  if (!u?.user) return json({ message: 'Not signed in' }, 401);
  let inp: { token?: string; product?: string };
  try { inp = await req.json(); } catch { return json({ message: 'Bad request' }, 400); }
  const token = String(inp.token || ''), product = String(inp.product || '');
  const kind = PRODUCTS[product];
  if (!token || token.length > 1000 || !kind) return json({ message: 'Bad request' }, 400);

  let gt: string;
  try { gt = await googleToken(); } catch (e) { return json({ message: 'Store check not set up yet', code: (e as Error).message }, 503); }
  const base = `https://androidpublisher.googleapis.com/androidpublisher/v3/applications/${PKG}/purchases`;
  const url = kind === 'subs' ? `${base}/subscriptionsv2/tokens/${encodeURIComponent(token)}` : `${base}/products/${product}/tokens/${encodeURIComponent(token)}`;
  const r = await fetch(url, { headers: { Authorization: `Bearer ${gt}` } });
  if (r.status === 404 || r.status === 400 || r.status === 410) return json({ premium: false, message: 'Purchase not found' });
  if (!r.ok) return json({ message: 'Store check failed' }, 502);
  const g = await r.json();

  let state = 'pending', expires: string | null = null, order: string | null = g.orderId || g.latestOrderId || null;
  if (kind === 'subs') {
    const li = (g.lineItems || []).find((x: { productId: string }) => x.productId === product);
    if (!li) return json({ premium: false, message: 'Wrong product' });
    expires = li.expiryTime || null;
    const s = String(g.subscriptionState || '');
    state = s === 'SUBSCRIPTION_STATE_ACTIVE' || s === 'SUBSCRIPTION_STATE_IN_GRACE_PERIOD' ? 'active'
      : s === 'SUBSCRIPTION_STATE_CANCELED' ? 'canceled'
      : s === 'SUBSCRIPTION_STATE_PENDING' ? 'pending' : 'expired';
  } else {
    // purchaseState 0 = purchased, 1 = canceled/refunded, 2 = pending
    state = g.purchaseState === 0 ? 'active' : g.purchaseState === 2 ? 'pending' : 'refunded';
  }
  const { error } = await admin.from('play_purchases').upsert({
    token, user_id: u.user.id, product, kind, state, expires_at: expires, order_id: order, updated_at: new Date().toISOString(),
  }, { onConflict: 'token' });
  if (error) return json({ message: 'Could not save' }, 500);
  const premium = (state === 'active' || state === 'canceled') && (!expires || Date.parse(expires) > Date.now());
  return json({ premium, state, expires_at: expires });
});
