// Zugangsdaten der Pakete. Ein Paket liest nur Namen, die sein eigenes Manifest nennt; sonst käme jedes Werkzeug an die Schlüssel aller.
import { KernError } from './types.ts';
import type { PackageName, Registry } from './types.ts';

export function secretsFor(registry: Pick<Registry, 'secrets'>, read: (name: string) => string | undefined): (pkg: PackageName) => (name: string) => string | undefined {
  return (pkg) => (name) => {
    if (!registry.secrets.get(pkg)?.has(name)) throw new KernError('definition', 'secret_not_declared');
    return read(name)?.trim() || undefined;
  };
}
