/* Strict XLSX template reader, no external scripts or formula evaluation. */
(function(root){
'use strict';
const dec=new TextDecoder('utf-8',{fatal:true}),max=64*1024*1024;
function fail(s){throw Error(s)}
function xml(s){if(/<!DOCTYPE|<!ENTITY/i.test(s))fail('Unsafe XML');const d=new DOMParser().parseFromString(s,'application/xml');if(d.getElementsByTagName('parsererror').length)fail('Invalid XML');return d}
const tags=(n,t)=>Array.from(n.getElementsByTagNameNS('*',t));
async function read(file,headers,limit){
 if(file.size>20*1024*1024)fail('File exceeds 20 MB');
 const a=new Uint8Array(await file.arrayBuffer()),v=new DataView(a.buffer),u16=i=>v.getUint16(i,true),u32=i=>v.getUint32(i,true);
 let e=a.length-22;while(e>=Math.max(0,a.length-65557)&&u32(e)!==0x06054b50)e--;if(e<0||u32(e)!==0x06054b50||u16(e+4)||u16(e+6))fail('Invalid XLSX ZIP');
 const entries=new Map();let p=u32(e+16),total=0;
 for(let i=0;i<u16(e+10);i++){if(p+46>a.length||u32(p)!==0x02014b50)fail('Invalid ZIP directory');const flags=u16(p+8),method=u16(p+10),size=u32(p+20),plain=u32(p+24),nl=u16(p+28),el=u16(p+30),cl=u16(p+32),off=u32(p+42),name=dec.decode(a.slice(p+46,p+46+nl));total+=plain;if(total>max||flags&1||entries.has(name))fail('Unsupported ZIP');entries.set(name,{method,size,plain,off});p+=46+nl+el+cl;}
 async function part(name){const z=entries.get(name);if(!z)fail('Missing '+name);const o=z.off;if(o+30>a.length||u32(o)!==0x04034b50)fail('Invalid ZIP member');const start=o+30+u16(o+26)+u16(o+28);if(start+z.size>a.length)fail('Truncated ZIP');let bytes=a.slice(start,start+z.size);if(z.method===8){const reader=new Blob([bytes]).stream().pipeThrough(new DecompressionStream('deflate-raw')).getReader();const chunks=[];let n=0;try{for(;;){const r=await reader.read();if(r.done)break;n+=r.value.length;if(n>z.plain||n>max)fail('Oversized ZIP member');chunks.push(r.value)}}finally{await reader.cancel().catch(()=>{})}bytes=new Uint8Array(n);let k=0;for(const b of chunks){bytes.set(b,k);k+=b.length}}else if(z.method!==0)fail('Unsupported compression');if(bytes.length!==z.plain)fail('Invalid ZIP size');return xml(dec.decode(bytes))}
 const wb=await part('xl/workbook.xml'),sheets=tags(wb,'sheet');if(sheets.length!==1)fail('Use the single-sheet template');
 const rid=sheets[0].getAttributeNS('http://schemas.openxmlformats.org/officeDocument/2006/relationships','id'),rels=await part('xl/_rels/workbook.xml.rels'),rel=tags(rels,'Relationship').find(x=>x.getAttribute('Id')===rid);if(!rel||rel.getAttribute('TargetMode')==='External')fail('Invalid worksheet relationship');let path=rel.getAttribute('Target');path=path.startsWith('/')?path.slice(1):'xl/'+path;if(!/^xl\/worksheets\/[A-Za-z0-9_.-]+\.xml$/.test(path))fail('Invalid sheet path');
 const shared=entries.has('xl/sharedStrings.xml')?tags(await part('xl/sharedStrings.xml'),'si').map(n=>tags(n,'t').map(t=>t.textContent).join('')):[];
 const rows=[],doc=await part(path);let last=0;
 for(const row of tags(doc,'row')){const rn=Number(row.getAttribute('r'));if(!Number.isInteger(rn)||rn<=last||rn>limit+1)fail('Invalid or excessive row number');last=rn;const cells=Array(headers.length).fill('');for(const c of tags(row,'c')){const m=/^([A-Z]+)([1-9][0-9]*)$/.exec(c.getAttribute('r')||'');if(!m||Number(m[2])!==rn)fail('Invalid cell reference');let idx=0;for(const ch of m[1])idx=idx*26+ch.charCodeAt(0)-64;idx--;if(tags(c,'f').length)fail('Formula not allowed at '+m[0]);const t=c.getAttribute('t'),raw=tags(c,'v')[0]?.textContent??'';let value=t==='inlineStr'?tags(c,'t').map(n=>n.textContent).join(''):t==='s'?shared[Number(raw)]:raw;if(value===undefined||['e','b','d'].includes(t))fail('Unsupported cell '+m[0]);if(idx>=headers.length){if(value.trim())fail('Extra column '+m[0]);continue}if(rn>1&&['code','reference','external_reference','po'].includes(headers[idx])&&value.trim()&&(!t||t==='n'))fail('Format '+m[0]+' as Text to preserve identifiers');if(rn>1&&headers[idx]==='date'&&value&&(!t||t==='n'))fail('Use YYYY-MM-DD as text in '+m[0]);cells[idx]=value.trim()}
 if(rn===1){if(cells.some((x,i)=>x!==headers[i]))fail('Template headers do not match')}else{if(rn!==rows.length+2)fail('Remove blank rows');if(cells.every(x=>!x))fail('Remove blank rows');rows.push(Object.fromEntries(headers.map((h,i)=>[h,cells[i]])))}
 }if(!rows.length)fail('No data rows');return rows;
}
root.RefWmsImport={read};
})(globalThis);
