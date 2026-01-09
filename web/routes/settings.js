import path from 'path';
import dns from 'dns';
import crypto from 'crypto';
import { requireLogin, userKeyFromSession } from '../lib/session.js';
import { ensureDir, readJson, writeJson, normalizeDomain } from '../lib/store.js';

export function installSettingsRoutes(app, DATA_DIR){
  const USERS_DIR = path.join(DATA_DIR,'users');
  const DOMAINS_DIR = path.join(DATA_DIR,'domains');
  ensureDir(USERS_DIR); ensureDir(DOMAINS_DIR);

  const userFile = (key)=>path.join(USERS_DIR, key+'.json');
  const domainFile = (key)=>path.join(DOMAINS_DIR, key+'.json');

  function readSettings(s){
    const key = userKeyFromSession(s);
    if (!key) return {};
    return readJson(userFile(key), {});
  }

  function writeSettings(s, next){
    const key = userKeyFromSession(s);
    if (!key) return;
    writeJson(userFile(key), next||{});
  }

  // GET settings
  app.get('/api/me/settings', (req,res)=>{
    const s = requireLogin(req,res); if(!s) return;
    res.json({ ok:true, settings: readSettings(s) });
  });

  // POST settings (minimal merge)
  app.post('/api/me/settings', (req,res)=>{
    const s = requireLogin(req,res); if(!s) return;
    const prev = readSettings(s) || {};
    const body = req.body || {};
    const next = {
      ...prev,
      ...body,
      logo: { ...(prev.logo||{}), ...(body.logo||{}) }
    };

    if (typeof next.customDomain === 'string'){
      next.customDomain = normalizeDomain(next.customDomain);
    }
    writeSettings(s, next);
    res.json({ ok:true, settings: next });
  });

  // Domain verify start: give TXT record
  app.post('/api/domain/verify/start', (req,res)=>{
    const s = requireLogin(req,res); if(!s) return;
    const key = userKeyFromSession(s);
    const domain = normalizeDomain(req.body && req.body.domain);
    if (!domain || domain.length<3 || !domain.includes('.')){
      return res.status(400).json({ ok:false, error:'bad_domain' });
    }
    const token = crypto.randomBytes(18).toString('hex');
    const fqdn = `_cssstudio.${domain}`;
    const recValue = `cssstudio-verify=${token}`;

    writeJson(domainFile(key), { domain, token, fqdn, recValue, exp: Date.now()+15*60*1000 });

    res.json({
      ok:true,
      domain,
      record: { type:'TXT', name:'_cssstudio', fqdn, value: recValue }
    });
  });

  // Domain verify check: resolve TXT
  app.post('/api/domain/verify/check', async (req,res)=>{
    const s = requireLogin(req,res); if(!s) return;
    const key = userKeyFromSession(s);
    const pend = readJson(domainFile(key), null);
    if (!pend || !pend.domain || !pend.token) return res.status(400).json({ ok:false, error:'no_pending' });
    if (Date.now() > (pend.exp||0)) return res.status(400).json({ ok:false, error:'expired' });

    try{
      const rows = await dns.promises.resolveTxt(pend.fqdn);
      const flat = [];
      for (const r of rows) for (const part of r) flat.push(String(part));
      const ok = flat.some(x=>x.includes(`cssstudio-verify=${pend.token}`));
      if (!ok) return res.json({ ok:true, verified:false, fqdn: pend.fqdn, found: flat.slice(0,10) });

      const prev = readSettings(s) || {};
      const next = { ...prev, customDomain: pend.domain };
      writeSettings(s, next);

      writeJson(domainFile(key), { ...pend, verified:true, verifiedAt: Date.now() });
      return res.json({ ok:true, verified:true, domain: pend.domain, settings: next });
    }catch(e){
      return res.status(502).json({ ok:false, error:'dns_failed', message:String(e && (e.message||e)) });
    }
  });
}
