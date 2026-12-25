import {writeFileSync as save, mkdtempSync, rmSync} from 'node:fs'
import {execFileSync as run} from 'node:child_process'
import {tmpdir} from 'node:os'
import {fileURLToPath} from 'node:url'
process.chdir(fileURLToPath(new URL('../Resources/AppIcon/',import.meta.url)))
const cocoa='#41252B'
const face=`<g transform="rotate(-9 512 512)">
<path fill="#EF7676" d="M256 479Q143 233 243 250Q355 269 405 361L631 364Q760 206 805 280Q826 353 755 503Z"/>
<path fill="#B94955" d="M261 413L233 305Q301 320 341 378ZM679 383Q728 319 774 315L751 429Z"/>
<path fill="#FFB49E" d="M199 583C199 438 327 316 512 316S825 438 825 583C825 751 680 792 512 792S199 751 199 583"/>
<path fill="#FFD7B5" d="M320 414Q477 274 677 397Q483 337 320 414"/>
<g fill="${cocoa}"><ellipse cx="349" cy="525" rx="29" ry="39"/><ellipse cx="675" cy="525" rx="29" ry="39"/></g>
<g fill="#FA8680"><ellipse cx="300" cy="601" rx="49" ry="24"/><ellipse cx="724" cy="601" rx="49" ry="24"/></g>
<rect x="361" y="540" width="302" height="193" rx="96" fill="#DE5764"/>
<rect x="361" y="529" width="302" height="184" rx="92" fill="#FF8187"/>
<g fill="${cocoa}"><ellipse cx="453" cy="624" rx="30" ry="46"/><ellipse cx="571" cy="624" rx="30" ry="46"/></g></g>`
const glint='<path fill="#FFE09C" d="M732 143Q740 230 821 240Q740 249 732 337Q721 249 643 240Q721 230 732 143"/>'
const svg=(body,box='0 0 1024 1024')=>`<svg xmlns="http://www.w3.org/2000/svg" viewBox="${box}" width="1024" height="1024">${body}</svg>\n`
const tile=svg(`<rect x="100" y="100" width="824" height="824" rx="184" fill="${cocoa}"/>${face}${glint}`)
save('appicon.svg',tile)
save('../../website/pig.svg',svg(face+glint,'145 112 730 730'))
const layers=['piglet','glint']
layers.forEach((n,i)=>save('AppIcon.icon/Assets/'+n+'.svg',svg([face,glint][i])))
save('AppIcon.icon/icon.json',JSON.stringify({fill:{solid:'srgb:0.25490,0.14510,0.16863,1.00000'},groups:layers.reverse().map(name=>({layers:[{'image-name':name+'.svg',name}],name})), 'supported-platforms':{squares:'shared'}},null,2)+'\n')
const png=(src,w,out)=>run('rsvg-convert',['-w',String(w),'-o',out,src])
const dir=mkdtempSync(tmpdir()+'/truffly-'),set=dir+'/Truffly.iconset'
run('mkdir',[set])
for(const n of [16,32,128,256,512])for(const m of [1,2])png('appicon.svg',n*m,set+'/icon_'+n+'x'+n+(m===2?'@2x':'')+'.png')
run('iconutil',['-c','icns',set,'-o','../AppIcon.icns'])
rmSync(dir,{recursive:true})
png('appicon.svg',512,'../../docs/logo.png')
for(const mode of ['','-dim','-paused']){
 const snout=mode==='-paused'?'<rect x="353" y="509" width="318" height="211" rx="98" fill="#FF8187"/><path stroke="#41252B" stroke-width="56" d="M448 564v113m128-113v113"/>':''
 save('tray'+mode+'.svg',svg(`<g opacity="${mode==='-dim'?0.45:1}"><rect x="112" y="112" width="800" height="800" rx="220" fill="${cocoa}"/>${face}${snout}</g>`,'100 100 824 824'))
 png('tray'+mode+'.svg',54,'tray'+mode+'.png')
}
