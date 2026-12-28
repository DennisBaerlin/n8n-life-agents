// Schreibt THIRD_PARTY_LICENSES: die Lizenztexte der Laufzeit-Pakete, die mit dem Abbild weitergegeben werden. Aufruf: README.md.
// node licenses.mjs <Ordner mit package-lock.json und node_modules> <Zieldatei>
// Ein Paket ohne Lizenztext bricht ab (Exit 1), dann entsteht keine Datei.
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

// Diese Pakete liefern gar keinen Text mit, auch nicht in der README. Er steht darum hier, wörtlich aus ihrer Quelle.
const SOURCE_TEXT = {
  // https://github.com/standard-webhooks/standard-webhooks, libraries/javascript/LICENSE; die LICENSE im Wurzelordner gilt der Spezifikation.
  standardwebhooks: `The MIT License

Copyright (c) 2023 Standard Webhooks

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.`,
};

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
  const text = licenseText(join(folder, path)) ?? SOURCE_TEXT[name];
  if (!text) {
    console.error(`${name} ${version}: kein Lizenztext im Paket`);
    process.exit(1);
  }
  return `==== ${name} ${version} (${license})\n\n${text}\n`;
});

writeFileSync(target, `npm packages of the agent service (provisioning/kern), distributed with the master image. Built by provisioning/kern/licenses.mjs.\n\n${blocks.join('\n')}`);
