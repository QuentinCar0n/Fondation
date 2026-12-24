(()=>{
const HUES=['blue','orange','purple','mint'],NS='http://www.w3.org/2000/svg';
const el=(tag,at={},text)=>{const e=document.createElementNS(NS,tag);for(const k in at)e.setAttribute(k,at[k]);if(text!==undefined)e.textContent=text;return e};
const html=(tag,cls,text)=>{const e=document.createElement(tag);if(cls)e.className=cls;if(text!==undefined)e.textContent=text;return e};
const num=v=>v===null||v===undefined||String(v).trim()===''||!isFinite(v)?null:+v;
const show=v=>v===null?'–':v.toLocaleString(undefined,{maximumFractionDigits:2});
const short=v=>{const a=Math.abs(v);return a>=1e6?+(v/1e6).toFixed(1)+'M':a>=1e4?+(v/1e3).toFixed(1)+'k':(+v.toFixed(4)).toLocaleString()};
function ticks(lo,hi){
  const raw=(hi-lo)/3||1,p=10**Math.floor(Math.log10(raw)),s=[1,2,2.5,5,10].map(m=>m*p).find(v=>v>=raw*.999);
  const out=[];for(let v=Math.floor(lo/s+1e-9)*s;;v+=s){out.push(+v.toFixed(10));if(v>=hi-s*1e-6)break}
  return out;
}
function read(f){
  const d=f.dataset,labels=(d.labels||'').split(',').map(s=>s.trim());
  let list=[];
  try{list=d.series?JSON.parse(d.series):d.values?[{name:'',values:d.values.split(',')}]:[]}catch{}
  list=(Array.isArray(list)?list:[]).filter(s=>Array.isArray(s?.values)).slice(0,4)
    .map((s,i)=>({name:String(s.name||''),values:s.values.map(num),c:`var(--fd-${list.length===1&&d.hue||HUES[i]})`}));
  return{labels,list,n:Math.max(0,...list.map(s=>s.values.length)),unit:d.unit?' '+d.unit:'',goal:num(d.goal),line:d.type==='line'};
}
function chart(f){
  const m=read(f),all=m.list.flatMap(s=>s.values).filter(v=>v!==null);
  f.querySelectorAll(':scope>:is(svg,.fd-read,.fd-sr,.fd-empty)').forEach(e=>e.remove());
  if(!all.length){f.append(html('p','fd-note fd-empty','No data'));return}
  const css=getComputedStyle(f),W=f.clientWidth-parseFloat(css.paddingLeft)-parseFloat(css.paddingRight);
  if(W<40)return;
  const rem=parseFloat(getComputedStyle(document.documentElement).fontSize),fs=rem*.75;
  const row=html('div','fd-read'),svg=el('svg',{'aria-hidden':'true'});f.append(row,svg);
  const wide=t=>{const e=el('text',{},t);svg.append(e);const w=e.getBBox().width;e.remove();return w};
  const ext=m.goal===null?all:[...all,m.goal];
  let lo=Math.min(...ext),hi=Math.max(...ext);
  if(!m.line||lo>0&&lo<(hi-lo)*.5){lo=Math.min(0,lo);hi=Math.max(0,hi)}
  if(lo===hi){lo-=1;hi+=1}
  const T=ticks(lo,hi),t0=T[0],t1=T.at(-1);
  const H=Math.round(Math.min(rem*9.5,W*.7)),top=fs*.6,axis=Math.max(...T.map(t=>wide(short(t))))+8,w=W-axis;
  const y=v=>top+(t1-v)/(t1-t0)*H,band=w/m.n,x=i=>band*(i+.5);
  const total=top+H+fs*1.9;
  svg.setAttribute('viewBox',`0 0 ${W} ${total}`);svg.style.height=total+'px';
  for(const t of T){
    svg.append(el('line',{x1:0,x2:w,y1:y(t),y2:y(t),class:t===0?'fd-zero':'fd-grid'}),el('text',{x:W,y:y(t)+fs*.35,'text-anchor':'end'},short(t)));
  }
  const L=i=>m.labels[i]||String(i+1),need=Math.max(...Array.from({length:m.n},(_,i)=>wide(L(i))))+8;
  const step=Math.max(1,Math.ceil(need/band));
  for(let i=m.n-1;i>=0;i-=step){
    const half=wide(L(i))/2;
    svg.append(el('text',{x:Math.max(half,Math.min(W-half,x(i))),y:total-fs*.35,'text-anchor':'middle'},L(i)));
  }
  const marks=Array.from({length:m.n},()=>[]);
  const k=m.list.length,bw=Math.max(1,Math.min(24,(band*.72-2*(k-1))/k));
  m.list.forEach((s,j)=>{
    const g=el('g',{style:'--c:'+s.c});svg.append(g);
    if(!m.line){
      s.values.forEach((v,i)=>{
        if(v===null)return;
        const a=y(v),b=y(0),left=x(i)-(k*bw+(k-1)*2)/2+j*(bw+2),r=Math.min(4,bw/2,Math.abs(a-b)),d=v<0?-1:1;
        const e=el('path',{class:'fd-bar',d:`M${left} ${b}V${a+d*r}Q${left} ${a} ${left+r} ${a}H${left+bw-r}Q${left+bw} ${a} ${left+bw} ${a+d*r}V${b}Z`});
        g.append(e);marks[i].push(e);
      });
      return;
    }
    const runs=[];let run=null;
    s.values.forEach((v,i)=>{if(v===null){run=null;return}if(!run)runs.push(run=[]);run.push([x(i),y(v)])});
    for(const r of runs){
      const p=r.map(q=>q.join(' ')).join('L');
      if(k===1)g.append(el('path',{class:'fd-area',d:`M${r[0][0]} ${y(t0)}L${p}L${r.at(-1)[0]} ${y(t0)}Z`}));
      g.append(el('path',{class:'fd-ln',d:'M'+p}));
    }
    s.dot=el('circle',{r:4.5,class:'fd-dot'});g.append(s.dot);
  });
  if(m.goal!==null){
    svg.append(el('line',{x1:0,x2:w,y1:y(m.goal),y2:y(m.goal),class:'fd-goal'}));
  }
  const last=m.n-1;
  function pick(i){
    const at=i??last;row.replaceChildren(html('b','',L(at)));
    for(const s of m.list){
      const v=s.values[at]??null,e=html('span');e.style.setProperty('--c',s.c);
      if(k>1)e.append(html('i'),s.name+' ');
      e.append(html('b','',show(v)),m.unit);row.append(e);
      if(s.dot){s.dot.style.display=v===null?'none':'';if(v!==null){s.dot.setAttribute('cx',x(at));s.dot.setAttribute('cy',y(v))}}
    }
    if(m.goal!==null)row.append(html('span','',(f.dataset.goalLabel||'Goal')+' '+show(m.goal)+m.unit));
    marks.forEach((g,n)=>g.forEach(e=>e.classList.toggle('fd-off',i!==undefined&&n!==i)));
  }
  pick();
  const over=e=>pick(Math.max(0,Math.min(last,Math.floor((e.clientX-svg.getBoundingClientRect().left)/band))));
  svg.onpointermove=over;svg.onpointerdown=over;svg.onpointerleave=()=>pick();
  const box=html('div','fd-sr'),t=html('table'),head=t.insertRow();
  ['',...m.list.map(s=>s.name||f.querySelector('figcaption')?.textContent||'')].forEach(h=>head.append(html('th','',h)));
  for(let i=0;i<m.n;i++){const r=t.insertRow();r.append(html('th','',L(i)));m.list.forEach(s=>r.append(html('td','',show(s.values[i]??null)+m.unit)))}
  box.append(t);f.append(box);
}
function table(t){
  const heads=[...t.querySelectorAll('thead th')].map(h=>h.textContent.trim());
  for(const r of t.tBodies)for(const row of r.rows)[...row.cells].forEach((c,i)=>{if(heads[i]&&!c.dataset.label)c.dataset.label=heads[i]});
  t.classList.remove('fd-stack');
  const room=t.parentElement.clientWidth,p=getComputedStyle(t.parentElement),inner=room-parseFloat(p.paddingLeft)-parseFloat(p.paddingRight);
  const em=parseFloat(getComputedStyle(t).fontSize);
  if(heads.length>1&&(t.offsetWidth>inner+1||heads.length>3&&inner<heads.length*6.5*em))t.classList.add('fd-stack');
}
function form(f){
  const to=window.webkit?.messageHandlers?.fondationArtifact||window.fondationArtifact;
  f.querySelectorAll('button:not([type=button])').forEach(b=>b.hidden=!to);
  f.addEventListener('submit',e=>{
    e.preventDefault();if(!to)return;
    const values={};new FormData(f).forEach((v,k)=>{if(typeof v==='string')values[k]=k in values?[].concat(values[k],v):v});
    to.postMessage({type:'form',name:f.getAttribute('name')||'',values});
  });
}
const layout=(e)=>{e.matches('.fd-chart')?chart(e):table(e)};
const seen=new WeakMap(),size=new ResizeObserver(list=>{
  for(const {target} of list){
    const w=target.clientWidth;if(seen.get(target)===w)continue;seen.set(target,w);
    (target.matches('.fd-chart')?[target]:[...target.children].filter(e=>e.matches('.fd-table'))).forEach(layout);
  }
});
function upgrade(){
  document.querySelectorAll('.fd-chart').forEach(e=>size.observe(e));
  document.querySelectorAll('.fd-table').forEach(e=>size.observe(e.parentElement));
  document.querySelectorAll('.fd-form').forEach(form);
}
document.readyState==='loading'?document.addEventListener('DOMContentLoaded',upgrade):upgrade();
document.addEventListener('fondationtheme',()=>document.querySelectorAll('.fd-chart,.fd-table').forEach(layout));
})();
