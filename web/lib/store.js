import fs from 'fs';
import path from 'path';

export function ensureDir(p){
  if (!fs.existsSync(p)) fs.mkdirSync(p, { recursive:true });
}

export function readJson(file, fallback){
  try{
    if (!fs.existsSync(file)) return fallback;
    return JSON.parse(fs.readFileSync(file,'utf8'));
  }catch(e){ return fallback; }
}

export function writeJson(file, obj){
  const tmp = file + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(obj,null,2));
  fs.renameSync(tmp, file);
}

export function normalizeDomain(d){
  d = String(d||'').trim().toLowerCase();
  d = d.replace(/^https?:\/\//,'').replace(/\/.*$/,'');
  return d;
}
