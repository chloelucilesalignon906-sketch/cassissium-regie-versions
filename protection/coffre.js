'use strict';
// Coffre pour la construction sur un Mac GitHub (dépôt public) : rien ne circule en clair.
// Chiffrement hybride : clé AES-256-GCM aléatoire, elle-même chiffrée en RSA-OAEP (SHA-256) pour le destinataire.
//   node coffre.js cles <prive.pem> <public.pem>
//   node coffre.js chiffrer <public.pem> <entrée> <sortie>
//   node coffre.js dechiffrer <prive.pem> <entrée> <sortie>
const crypto = require('crypto');
const fs = require('fs');
const [cmd, cle, a, b] = process.argv.slice(2);
const OAEP = { padding: crypto.constants.RSA_PKCS1_OAEP_PADDING, oaepHash: 'sha256' };
if (cmd === 'cles') {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('rsa', { modulusLength: 3072 });
  fs.writeFileSync(cle, privateKey.export({ type: 'pkcs8', format: 'pem' }), { mode: 0o600 });
  fs.writeFileSync(a, publicKey.export({ type: 'spki', format: 'pem' }));
} else if (cmd === 'chiffrer') {
  const k = crypto.randomBytes(32); const iv = crypto.randomBytes(12);
  const enveloppe = crypto.publicEncrypt({ key: fs.readFileSync(cle), ...OAEP }, k);
  const c = crypto.createCipheriv('aes-256-gcm', k, iv);
  const data = Buffer.concat([c.update(fs.readFileSync(a)), c.final()]);
  const t = Buffer.alloc(4); t.writeUInt32BE(enveloppe.length);
  fs.writeFileSync(b, Buffer.concat([t, enveloppe, iv, c.getAuthTag(), data]));
} else if (cmd === 'dechiffrer') {
  const f = fs.readFileSync(a); const n = f.readUInt32BE(0);
  const k = crypto.privateDecrypt({ key: fs.readFileSync(cle), ...OAEP }, f.subarray(4, 4 + n));
  const d = crypto.createDecipheriv('aes-256-gcm', k, f.subarray(4 + n, 16 + n));
  d.setAuthTag(f.subarray(16 + n, 32 + n));
  fs.writeFileSync(b, Buffer.concat([d.update(f.subarray(32 + n)), d.final()]));
} else { console.error('usage : cles | chiffrer | dechiffrer'); process.exit(2); }
