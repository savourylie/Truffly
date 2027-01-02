import {writeFileSync as save, mkdtempSync, rmSync} from 'node:fs'
import {execFileSync as run} from 'node:child_process'
import {tmpdir} from 'node:os'
import {fileURLToPath} from 'node:url'
process.chdir(fileURLToPath(new URL('../Resources/AppIcon/',import.meta.url)))
const cocoa='#41252B',forest='#7FAE8B'
// Both layers share one placement: centered in the tile, head tilted.
const placed=body=>`<g transform="translate(512 538) scale(1.02) rotate(-9) translate(-512 -495)">${body}</g>`
const stroke=(color,width,d)=>`<path fill="none" stroke="${color}" stroke-width="${width}" stroke-linecap="round" stroke-linejoin="round" d="${d}"/>`
// `small` leaves out what blurs at 16 and 32 px: crayon strokes, knobs and veins. `paused` shuts the eyes and turns the nostrils into pause bars.
const face=({small=false,paused=false}={})=>placed(`
<path fill="#F08380" d="M258 482C196 372 150 262 236 250C318 242 384 300 412 364ZM628 362C678 292 776 226 808 284C832 346 798 424 752 506Z"/>
<path fill="#C9555F" d="M268 424C244 384 226 340 232 310C284 312 322 340 346 380ZM676 384C706 346 742 322 776 318C780 356 768 396 748 432Z"/>
<path fill="#FFB49E" d="M198 588C193 441 330 319 507 315C692 311 821 433 826 579C830 750 686 797 514 794C342 791 202 751 198 588Z"/>
<path fill="#FA8F88" d="M250 604C252 580 348 574 352 600C352 632 252 636 250 604ZM674 600C678 574 772 576 775 602C772 634 676 630 674 600Z"/>
${small?'':stroke('#FFD3BC',15,'M300 440l34-32M338 446l44-42M388 434l22-20')+stroke('#EA6A6C',10,'M274 616l16-24M300 618l17-26M700 616l16-24M726 618l17-26')}
${paused?stroke(cocoa,26,'M300 524Q326 552 354 526M672 524Q700 552 728 524')
:`<path fill="${cocoa}" d="M350 486C369 486 379 504 378 527C378 549 366 565 348 564C330 564 320 546 320 524C321 502 332 486 350 486ZM676 485C695 485 704 504 704 526C703 549 692 565 674 564C656 563 646 545 647 523C647 501 658 485 676 485Z"/>`}
<path fill="#FF7F86" d="M360 622C356 556 392 530 456 528L572 527C634 527 667 560 665 620C663 682 630 715 566 715L452 716C392 716 363 686 360 622Z"/>
${paused?`<path stroke="${cocoa}" stroke-width="50" d="M454 562v122M571 562v122"/>`
:`<path fill="${cocoa}" d="M454 576C474 575 484 598 484 623C484 650 472 669 453 670C434 670 423 648 423 622C424 597 435 577 454 576ZM572 575C592 575 602 598 601 624C601 650 589 669 570 669C551 669 541 647 541 622C541 596 553 576 572 575Z"/>`}`)
const truffle=(small=false)=>placed(`<g transform="translate(516 356) rotate(7) scale(.86) translate(-534 -394)">
<path fill="#3B2529" d="M398,352C390 336 388 316 392 300C396 284 411 276 420 262C429 248 428 231 440 222C452 213 471 221 486 214C501 207 506 189 522 186C538 183 556 194 572 196C588 198 600 191 612 198C624 205 629 224 640 236C651 248 665 248 672 262C679 276 678 293 676 310C674 327 674 342 664 356C654 370 641 381 622 388C603 395 582 394 560 396C538 398 523 399 500 398C477 397 455 398 436 390C417 382 406 368 398 352Z"/>
<path fill="#A87660" d="M548 232C604 214 652 250 656 304C658 350 622 374 580 366C540 356 520 324 522 288C522 262 530 240 548 232Z"/>
${small?'':stroke('#7A5450',12,'M432 300q12-20 30-12M470 246q16-14 30 0M452 350q14-14 30-2M494 302q8-12 20-8M506 364q12-10 24-2M420 342q4-8 10-10')+stroke('#FFEBD2',13,'M548 262C572 270 578 292 566 312C558 328 566 344 582 348M578 288C598 282 602 264 600 246M570 310C594 306 604 322 626 318C634 315 638 310 643 308M604 314C606 330 612 340 619 347M606 268C617 273 625 272 633 267')}</g>`)
const svg=(body,box='0 0 1024 1024')=>`<svg xmlns="http://www.w3.org/2000/svg" viewBox="${box}" width="1024" height="1024">${body}</svg>\n`
const tile=small=>svg(`<rect x="100" y="100" width="824" height="824" rx="184" fill="${forest}"/>${face({small})}${truffle(small)}`)
save('appicon.svg',tile(false))
save('appicon-small.svg',tile(true))
save('../../website/pig.svg',svg(face()+truffle(),'136 166 730 730'))
// Top layer first.
const layers={truffle:truffle(),piglet:face()}
for(const name in layers)save('AppIcon.icon/Assets/'+name+'.svg',svg(layers[name]))
const channels=[1,3,5].map(i=>(parseInt(forest.slice(i,i+2),16)/255).toFixed(5))
save('AppIcon.icon/icon.json',JSON.stringify({fill:{solid:`srgb:${channels},1.00000`},groups:Object.keys(layers).map(name=>({layers:[{'image-name':name+'.svg',name}],name})), 'supported-platforms':{squares:'shared'}},null,2)+'\n')
const png=(src,w,out)=>run('rsvg-convert',['-w',String(w),'-o',out,src])
const dir=mkdtempSync(tmpdir()+'/truffly-'),set=dir+'/Truffly.iconset'
run('mkdir',[set])
for(const n of [16,32,128,256,512])for(const m of [1,2])png(n*m<=32?'appicon-small.svg':'appicon.svg',n*m,set+'/icon_'+n+'x'+n+(m===2?'@2x':'')+'.png')
run('iconutil',['-c','icns',set,'-o','../AppIcon.icns'])
rmSync(dir,{recursive:true})
png('appicon.svg',512,'../../docs/logo.png')
// The Windows and Linux tray, in color: those trays don't recolor icons.
for(const mode of ['','-dim','-paused']){
 save('tray'+mode+'.svg',svg(`<g opacity="${mode==='-dim'?0.45:1}"><rect x="112" y="112" width="800" height="800" rx="220" fill="${forest}"/>${face({small:true,paused:mode==='-paused'})}${truffle(true)}</g>`,'100 100 824 824'))
 png('tray'+mode+'.svg',54,'tray'+mode+'.png')
}
// The Mac menu bar: black and alpha only, a template image that macOS colors. 10 units to the point, drawn at 18 points, so 36 px is 2x.
const glyph={
 head:'M15 118C14 84 46 62 89 61C134 60 164 84 166 115C168 154 133 168 91 168C48 168 16 155 15 118Z',
 snout:'M55 126C54 109 65 104 79 104L103 104C118 104 127 111 127 126C127 142 118 149 103 149L79 149C64 149 55 142 55 126Z',
 truffle:'M56 51C49 47 48 38 54 34C51 25 59 17 68 20C70 10 82 7 89 13C96 6 109 9 110 18C120 15 129 23 125 32C133 37 131 48 123 51C117 57 109 56 104 55C98 59 88 59 83 56C76 59 62 58 56 51Z'}
const mask=(id,cutout)=>`<mask id="${id}" maskUnits="userSpaceOnUse" x="-20" y="-20" width="220" height="220"><path fill="#fff" d="M-20-20h220v220h-220z"/>${cutout}</mask>`
const menubar=paused=>`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 180 180" width="180" height="180"><defs>
${mask('around-truffle',`<path d="${glyph.truffle}" stroke="#000" stroke-width="18"/>`)}
${mask('behind-head',`<path d="${glyph.head}"/>`)}
${mask('nostrils',paused?'<path d="M74 112h11v29h-11zM97 112h11v29h-11z"/>':'<ellipse cx="78" cy="126.5" rx="7" ry="11"/><ellipse cx="104" cy="126.5" rx="7" ry="11"/>')}
${mask('vein',stroke('#000',7,'M134 30C120 26 112 32 106 38M106 38C102 31 98 27 91 28M106 38C104 43 101 46 96 47'))}
</defs><g transform="rotate(-6 90 100)">
<g mask="url(#around-truffle)" fill="none" stroke="#000" stroke-width="12" stroke-linejoin="round"><path mask="url(#behind-head)" d="M29 100C14 72 9 46 20 41C33 37 50 46 62 66M151 100C166 70 171 43 160 39C147 36 131 46 118 66"/><path d="M21 118C20 88 49 67 89 67C131 66 158 88 160 115C162 149 130 162 91 162C50 162 22 150 21 118Z"/></g>
${paused?stroke('#000',9,'M35 107Q43 115 50 107M130 107Q137 115 145 107'):'<ellipse cx="42" cy="108" rx="8.5" ry="10.5"/><ellipse cx="139" cy="107" rx="8.5" ry="10.5"/>'}
<path mask="url(#nostrils)" d="${glyph.snout}"/>
<path mask="url(#vein)" d="${glyph.truffle}"/></g></svg>\n`
for(const mode of ['','-paused']){
 save('menubar'+mode+'.svg',menubar(mode==='-paused'))
 png('menubar'+mode+'.svg',36,'menubar'+mode+'.png')
}
