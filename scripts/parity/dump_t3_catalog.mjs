// Vide le catalogue Lingui anglais de T3 Code (bundle en-*.js) en TSV : id \t texte.
// Usage : node dump_t3_catalog.mjs <chemin absolu du bundle en-*.js copié en .mjs>
const m = await import(process.argv[2]);
const flat = v => typeof v === 'string' ? v
  : Array.isArray(v) ? v.map(x => typeof x === 'string' ? x
      : Array.isArray(x) ? (x.length > 2 && typeof x[2] === 'object' && !Array.isArray(x[2])
          ? flat(x[2].other ?? Object.values(x[2])[0]) : '{' + x[0] + '}')
      : flat(x)).join('')
  : JSON.stringify(v);
const out = [];
for (const [k, v] of Object.entries(m)) out.push(k + '\t' + flat(v).replace(/[\t\n]/g, ' '));
console.log(out.join('\n'));
