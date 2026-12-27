// Die Fall-Dateien des Repos für den Finanz-Agenten; eigene Datei, weil alle zusammen an die Zeitgrenze je Test-Datei stoßen.
import { test } from 'node:test';
import { repoCases } from './e2e_runner.ts';

test('Fall-Dateien des Repos gegen den Finanz-Agenten', (t) => repoCases(t, (agent) => agent === 'finance'));
