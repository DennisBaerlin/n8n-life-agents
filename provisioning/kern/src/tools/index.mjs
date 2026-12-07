// Bausteine des Kerns, die nicht aus einem n8n-Ablauf erzeugt werden:
//   services: Werkzeuge anderer Pakete, die n8n über agent.sub_dispatch_tool ruft; Schlüssel "<paket>:<dienst>" -> Funktion (start, ctx, deps).
//   custom:   Schritte von Hand für einzelne Knoten ("<ablauf>#<knoten>") oder ganze Unter-Abläufe ("call:<ablauf>").
// Was fehlt, nennt missingParts (src/agent.mjs); der Dienst startet einen Agenten nur ohne offene Teile.
export const services = {};
export const custom = {};
