import crypto from 'crypto';
import { parseCookies, setCookie, clearCookie, isHttps, getHost } from './http.js';

export function setSession(res, req, sessionObj){
  const b64 = Buffer.from(JSON.stringify(sessionObj)).toString('base64');
  setCookie(res, 'css_session', b64, { httpOnly:true, secure:isHttps(req), sameSite:'Lax', maxAge:60*60*24*7 });
}

export function readSession(req){
  const c = parseCookies(req);
  let s=null;
  try{
    if (c && c.css_session) s = JSON.parse(Buffer.from(String(c.css_session),'base64').toString('utf8'));
  }catch(e){ s=null; }
  return s;
}

export function logout(res, req){
  clearCookie(res, 'css_session', req);
}

export function requireLogin(req, res){
  const s = readSession(req);
  const ok = !!(s && s.provider && s.id);
  if (!ok){
    res.status(401).json({ ok:false, error:'login_required' });
    return null;
  }
  return s;
}

export function userKeyFromSession(s){
  if (!s) return '';
  const p = String(s.provider||'');
  const id = String(s.id||'');
  return (p && id) ? (p+'_'+id) : '';
}

// ---------- return-host + ticket exchange ----------
const TICKETS = new Map(); // ticket -> {sess, exp}

export function setReturnHost(res, req){
  const host = getHost(req);
  const h = host.toLowerCase();
  if (h && h !== 'cssstudio.app' && h !== 'www.cssstudio.app' && !h.endsWith('.cssstudio.app')){
    setCookie(res, 'css_return_host', host, { httpOnly:true, secure:isHttps(req), sameSite:'Lax', maxAge:600 });
  }else{
    clearCookie(res, 'css_return_host', req);
  }
}

export function readReturnHost(req){
  const c = parseCookies(req);
  return String(c.css_return_host||'');
}

export function createTicket(sess, ttlSec=90){
  const ticket = crypto.randomBytes(24).toString('hex');
  TICKETS.set(ticket, { sess, exp: Date.now()+ttlSec*1000 });
  return ticket;
}

export function consumeTicket(ticket){
  const it = TICKETS.get(ticket);
  if (!it) return null;
  TICKETS.delete(ticket);
  if (Date.now() > it.exp) return null;
  return it.sess;
}
