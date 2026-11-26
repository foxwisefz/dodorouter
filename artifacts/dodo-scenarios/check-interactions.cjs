const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const {JSDOM, VirtualConsole} = require('/private/tmp/dodo-pitch-qa-verified/node_modules/jsdom');
const root=path.join(__dirname,'dist'), errors=[];
const vc=new VirtualConsole();vc.on('jsdomError',e=>errors.push(e.message));
const dom=new JSDOM(fs.readFileSync(path.join(root,'index.html'),'utf8'),{url:'http://localhost/',runScripts:'outside-only',virtualConsole:vc});
const w=dom.window,d=w.document;
Object.defineProperty(w,'innerWidth',{value:1440,writable:true});Object.defineProperty(w,'innerHeight',{value:900,writable:true});
w.HTMLDialogElement.prototype.showModal=function(){this.open=true};w.HTMLDialogElement.prototype.close=function(){this.open=false};
w.eval(fs.readFileSync(path.join(root,'app.js'),'utf8'));
let checks=0;function check(value,label){assert.ok(value,label);checks++}
function click(s){const e=d.querySelector(s);assert.ok(e,s);e.click()}
function key(k){d.dispatchEvent(new w.KeyboardEvent('keydown',{key:k,bubbles:true}))}
check(d.querySelectorAll('.slide').length===9,'nine slides');
check(!d.querySelector('.slide button,.slide select,.slide input'),'no app controls in slides');
check(d.querySelector('#previous').disabled,'opening back disabled');
for(let i=0;i<9;i++){
 click(`#overview-grid [data-slide="${i}"]`);
 check(d.querySelectorAll('.slide:not([hidden])').length===1,'one slide visible');
 check(d.querySelector('#page-count').textContent===`${i+1} / 9`,'slide count');
 check(d.querySelector('#notes-content').textContent.length>300,'notes follow slide');
 click('#notes-button');check(d.querySelector('#notes-dialog').open,'notes open');
 const before=d.querySelector('#page-count').textContent;key('ArrowRight');check(d.querySelector('#page-count').textContent===before,'notes block navigation');
 click('[data-close="notes-dialog"]');check(!d.querySelector('#notes-dialog').open,'notes close');
}
check(d.querySelector('#next').disabled,'last slide next disabled');key('Home');check(d.querySelector('#page-count').textContent==='1 / 9','Home');key('ArrowRight');check(d.querySelector('#page-count').textContent==='2 / 9','right');key('ArrowLeft');check(d.querySelector('#page-count').textContent==='1 / 9','left');key(' ');check(d.querySelector('#page-count').textContent==='2 / 9','space');key('End');check(d.querySelector('#page-count').textContent==='9 / 9','End');key('n');check(d.querySelector('#notes-dialog').open,'N shortcut');click('[data-close="notes-dialog"]');key('o');check(d.querySelector('#overview-dialog').open,'O shortcut');click('[data-slide="0"]');check(!d.querySelector('#overview-dialog').open,'choosing slide closes overview');
for(const [width,height] of [[1920,1080],[1440,900],[1366,768],[1024,768],[844,390],[390,844]]){w.innerWidth=width;w.innerHeight=height;w.dispatchEvent(new w.Event('resize'));const scale=Number(d.querySelector('#stage').dataset.scale);check(scale>0,'positive scale');check(scale*1600<=width-24+.001,'width fits');check(scale*900<=height-(width<=600?54:66)-24+.001,'height fits');}
const ids=[...d.querySelectorAll('[id]')].map(e=>e.id);check(new Set(ids).size===ids.length,'unique ids');
for(const s of d.querySelectorAll('.slide'))check(d.getElementById(s.getAttribute('aria-labelledby')),'labeled slide');
const text=d.querySelector('#stage').textContent;check(!/Jesse|Frankling|Shivek|Grayson|Kamau|Sketchdeck|177 calls|905809662/i.test(text),'no identifiable meeting content');
check(Math.abs((.12-.042)/.12-.65)<1e-12,'65 percent savings');check(.12*25000===3000&&.042*25000===1050,'projection');check(Math.abs((960/4000)/(1200/12000)-2.4)<1e-12,'unit cost ratio');check(3000/4800*100===62.5,'feature share');check(Math.abs((80000*3+540000*.3)/1e6-.402)<1e-12,'cache pricing');
check(errors.length===0,`runtime errors: ${errors.join('; ')}`);process.stdout.write(JSON.stringify({checks,errors,status:'passed'},null,2)+'\n');dom.window.close();
