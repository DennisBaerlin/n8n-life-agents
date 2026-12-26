// Schreibt THIRD_PARTY_LICENSES: die Lizenztexte der Laufzeit-Pakete, die mit dem Abbild weitergegeben werden. Aufruf: README.md.
// node licenses.mjs <Ordner mit package-lock.json und node_modules> <Zieldatei>
// Ein Paket ohne Lizenztext bricht ab (Exit 1), dann entsteht keine Datei.
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

// Diese Pakete liefern nachgesehen gar keinen Text mit, auch nicht in der README: Der Hinweis nennt dann das Feld und die Herkunft.
const NO_TEXT = ['standardwebhooks'];

const [folder, target] = process.argv.slice(2);
const lock = JSON.parse(readFileSync(join(folder, 'package-lock.json'), 'utf8'));

// Ohne Leerzeichen am Zeilenende: Der Commit-Haken nähme sie sonst weg, und die Datei wäre nicht mehr der Stand des Skripts.
const clean = (text) => text.replace(/\r\n?/g, '\n').replace(/[ \t]+$/gm, '').trim();

function licenseText(dir) {
  const files = readdirSync(dir).sort();
  const own = files.filter((name) => /^(licen[cs]e|notice|copying)/i.test(name));
  if (own.length > 0) return own.map((name) => clean(readFileSync(join(dir, name), 'utf8'))).join('\n\n');
  // Manche Pakete drucken den vollen Text nur als letzten Abschnitt der README.
  const readme = files.find((name) => /^readme/i.test(name));
  const section = readme && readFileSync(join(dir, readme), 'utf8').split(/^## licen[cs]e\s*$/im)[1];
  return section && /^copyright /im.test(section) && /permission/i.test(section) ? clean(section) : undefined;
}

const blocks = Object.entries(lock.packages).filter(([path, entry]) => path !== '' && !entry.dev).map(([path, { version, license }]) => {
  const name = path.replace(/^.*node_modules\//, '');
  let text = licenseText(join(folder, path));
  if (!text && NO_TEXT.includes(name)) {
    text = `The npm package ships no license text; license field: ${license}. Source: ${JSON.parse(readFileSync(join(folder, path, 'package.json'), 'utf8')).repository}`;
  }
  if (!text) {
    console.error(`${name} ${version}: kein Lizenztext im Paket`);
    process.exit(1);
  }
  return `==== ${name} ${version} (${license})\n\n${text}\n`;
});

writeFileSync(target, `npm packages of the agent service (provisioning/kern), distributed with the master image. Built by provisioning/kern/licenses.mjs.\n\n${blocks.join('\n')}`);
