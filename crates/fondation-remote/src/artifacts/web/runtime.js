(()=>{
const root=document.documentElement;
const blocks='.fd-card,.fd-metric,.fd-chart,.fd-table,.fd-flow,.fd-timeline,.fd-form,.fd-note,section,figure,table';
window.fondation={
  // The app calls this while the page is open: {mode, theme, textScale, tokens}. Every field is optional.
  setTheme(t){
    const set=(k,v)=>{if(v===undefined)return;v?root.setAttribute(k,v):root.removeAttribute(k)};
    set('data-fd-mode',t.mode);set('data-fd-theme',t.theme);
    if(t.textScale)root.style.setProperty('--fd-text-scale',t.textScale);
    for(const [k,v] of Object.entries(t.tokens||{}))if(k.startsWith('--fd-'))root.style.setProperty(k,v);
    document.dispatchEvent(new CustomEvent('fondationtheme',{detail:t}));
  },
  // A token as a plain color, for canvas drawing: fondation.color('blue').
  color(name){
    const s=document.createElement('i');s.style.color='var(--fd-'+name+')';
    root.append(s);const c=getComputedStyle(s).color;s.remove();return c;
  },
  // The block under a point, so a person can ask for a change there: {id, label} or null.
  blockAt(x,y){
    const e=document.elementFromPoint(x,y)?.closest(blocks);if(!e)return null;
    const id=e.id||'block-'+([...document.querySelectorAll(blocks)].indexOf(e)+1);
    const name=e.querySelector('h1,h2,h3,figcaption,caption,b,span')||e;
    return{id,label:name.textContent.trim().replace(/\s+/g,' ').slice(0,80)};
  }
};
})();
