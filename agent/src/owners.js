/** Owner filter for the agent (Olympix BugPoCer 5.2.1, documented in OLYMPIX_RESPONSE.md, O-05). */
export function ownerAllowed(cfg, owner) {
  if (cfg.owners === "*") return true;
  return Boolean(owner) && cfg.owners.includes(String(owner).toLowerCase());
}

export function ownersLabel(cfg) {
  if (cfg.owners === "*") return "any owner (public)";
  if (!cfg.owners.length) return "NONE: set MANDATE_OWNERS";
  return cfg.owners.map((o) => `${o.slice(0, 6)}…${o.slice(-4)}`).join(", ");
}
