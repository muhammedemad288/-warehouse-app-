/* Minimal Office Open XML writer: plain strings never become formulas. */
(function(root){
'use strict';
const enc=new TextEncoder(),u16=(a,n)=>a.push(n&255,n>>>8&255),u32=(a,n)=>{u16(a,n);u16(a,n>>>16)};
const table=Uint32Array.from({length:256},(_,i)=>{for(let k=0;k<8;k++)i=i&1?0xedb88320^(i>>>1):i>>>1;return i>>>0});
function crc(b){let c=0xffffffff;for(const v of b)c=table[(c^v)&255]^(c>>>8);return(c^0xffffffff)>>>0}
function zip(files){let offset=0;const parts=[],central=[];for(const [name,content] of files){const n=enc.encode(name),b=enc.encode(content),c=crc(b),h=[];u32(h,0x04034b50);u16(h,20);u16(h,0x800);u16(h,0);u16(h,0);u16(h,33);u32(h,c);u32(h,b.length);u32(h,b.length);u16(h,n.length);u16(h,0);parts.push(Uint8Array.from(h),n,b);const d=[];u32(d,0x02014b50);u16(d,20);u16(d,20);u16(d,0x800);u16(d,0);u16(d,0);u16(d,33);u32(d,c);u32(d,b.length);u32(d,b.length);u16(d,n.length);u16(d,0);u16(d,0);u16(d,0);u16(d,0);u32(d,0);u32(d,offset);central.push(Uint8Array.from(d),n);offset+=h.length+n.length+b.length}const size=central.reduce((s,b)=>s+b.length,0),end=[];u32(end,0x06054b50);u16(end,0);u16(end,0);u16(end,files.length);u16(end,files.length);u32(end,size);u32(end,offset);u16(end,0);return new Blob([...parts,...central,Uint8Array.from(end)],{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'})}
const xml=v=>String(v??'').replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/g,'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&apos;'}[c]));
const decl='<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',ns='http://schemas.openxmlformats.org/spreadsheetml/2006/main',rel='http://schemas.openxmlformats.org/officeDocument/2006/relationships',pkg='http://schemas.openxmlformats.org/package/2006/relationships';
function col(i){let r='';for(i++;i;i=Math.floor((i-1)/26))r=String.fromCharCode(65+(i-1)%26)+r;return r}
function sheet(spec){
 const {rows,textColumns}=spec;
 const header=spec.header||1;
 if(rows.length>1048576)throw Error('Excel row limit');
 const columnCount=Math.max(1,...rows.slice(0,header).map(row=>row.length));
 const last=col(columnCount-1);
 const columns=Array.from({length:columnCount},(_,i)=>{
  const title=String(rows[header-1]?.[i]??'');
  const width=Math.max(16,Math.min(44,Math.ceil(title.length*.7)+4));
  return '<col min="'+(i+1)+'" max="'+(i+1)+'" width="'+width+'" customWidth="1"'+
   (textColumns?.includes(i)?' style="2"':'')+'/>';
 }).join('');
 const data=rows.map((row,i)=>{
  const isHeader=i+1===header;
  const style=isHeader?' s="1"':'';
  const cells=row.map((value,j)=>{
   const ref=col(j)+(i+1);
   if(typeof value==='number'&&Number.isFinite(value))return '<c r="'+ref+'"'+style+'><v>'+value+'</v></c>';
   return '<c r="'+ref+'" t="inlineStr"'+style+'><is><t xml:space="preserve">'+xml(value)+'</t></is></c>';
  }).join('');
  return '<row r="'+(i+1)+'"'+(isHeader?' ht="32" customHeight="1"':'')+'>'+cells+'</row>';
 }).join('');
 return decl+'<worksheet xmlns="'+ns+'"><sheetViews><sheetView workbookViewId="0"><pane ySplit="'+header+
  '" topLeftCell="A'+(header+1)+'" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews><cols>'+
  columns+'</cols><sheetData>'+data+'</sheetData><autoFilter ref="A'+header+':'+last+Math.max(header,rows.length)+'"/></worksheet>';
}
function create(sheets){const files=[['[Content_Types].xml',decl+'<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'+sheets.map((_,i)=>'<Override PartName="/xl/worksheets/sheet'+(i+1)+'.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>').join('')+'</Types>'],['_rels/.rels',decl+'<Relationships xmlns="'+pkg+'"><Relationship Id="rId1" Type="'+rel+'/officeDocument" Target="xl/workbook.xml"/></Relationships>'],['xl/workbook.xml',decl+'<workbook xmlns="'+ns+'" xmlns:r="'+rel+'"><sheets>'+sheets.map((s,i)=>'<sheet name="'+xml(s.name)+'" sheetId="'+(i+1)+'" r:id="rId'+(i+1)+'"/>').join('')+'</sheets></workbook>'],['xl/_rels/workbook.xml.rels',decl+'<Relationships xmlns="'+pkg+'">'+sheets.map((_,i)=>'<Relationship Id="rId'+(i+1)+'" Type="'+rel+'/worksheet" Target="worksheets/sheet'+(i+1)+'.xml"/>').join('')+'<Relationship Id="rIdStyle" Type="'+rel+'/styles" Target="styles.xml"/></Relationships>'],['xl/styles.xml',decl+'<styleSheet xmlns="'+ns+'"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><color rgb="FFFFFFFF"/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF08254B"/><bgColor indexed="64"/></patternFill></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1"><alignment vertical="center" wrapText="1"/></xf><xf numFmtId="49" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>']];sheets.forEach((s,i)=>files.push(['xl/worksheets/sheet'+(i+1)+'.xml',sheet(s)]));return zip(files)}
function csv(rows){
 const cell=value=>{
  const input=String(value??'');
  const safe=typeof value!=='number'&&(/^[\t\r\n]/.test(input)||/^[=+\-@＝＋－＠]/u.test(input.trimStart()))?"'"+input:input;
  return '"'+safe.replaceAll('"','""')+'"';
 };
 return '\ufeff'+rows.map(row=>row.map(cell).join(',')).join('\r\n');
}
root.RefWmsXlsx={create,csv};
})(globalThis);
