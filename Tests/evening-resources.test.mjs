import {test} from 'node:test'
import assert from 'node:assert/strict'
import {readFileSync, readdirSync} from 'node:fs'

const app = new URL('../App/', import.meta.url)
const assets = new URL('Assets.xcassets/', app)
test('Every evening pose, guest, background, cover and control has intact PNG or JPEG signatures', () => {
  const expected = [
    ...'idle welcome listening thinking speaking music dancing dj party laughing surprised goodbye host confused toast'.split(' ').map(x => 'mascot_'+x),
    ...['male','female'].flatMap(x => [1,2,3].map(n => 'avatar-'+x+'-0'+n)),
    ...['music','karaoke','entertainment'].map(x=>'background-'+x),
    ...['NightDrive','NightParty','OldSchool','SummerNights'].map(x=>'MusicCover'+x),
    ...'mic mic-off queue history settings previous next play pause games music karaoke heart heart-fill'.split(' ').map(x=>'one-'+x),
    'BrandLogo','BrandMark'
  ]
  const dirs = readdirSync(assets)
  for (const item of expected) assert.ok(dirs.includes(item+'.imageset'), item)
  for (const dir of dirs.filter(x=>x.endsWith('.imageset'))) {
    const base = new URL(dir+'/',assets)
    const images = JSON.parse(readFileSync(new URL('Contents.json',base))).images
    assert.ok(images.some(x=>x.filename),dir)
    for (const {filename} of images.filter(x=>x.filename)) {
      assert.ok(readdirSync(base).includes(filename), filename)
      const buf = readFileSync(new URL(filename,base))
      if (filename.endsWith('.jpg')) {
        assert.equal(buf.readUInt16BE(0),0xffd8,filename)
        assert.equal(buf.readUInt16BE(buf.length-2),0xffd9,filename)
        continue
      }
      assert.equal(buf.subarray(0,8).toString('hex'),'89504e470d0a1a0a',filename)
      assert.equal(buf.subarray(-8,-4).toString(),'IEND',filename)
    }
  }
})
test('Evening sources, font and license are linked into the app',()=>{
  const project = readFileSync(new URL('../PlusOne.xcodeproj/project.pbxproj', app),'utf8')
  for(const file of ['Evening.swift','OneDesign.swift','OneIcon.swift','GoogleSans.ttf','GoogleSans-OFL.txt']) {
    assert.ok(readFileSync(new URL(file,app)).length > 100)
    const ref = project.split('\n').find(line=>line.includes('path = "'+file+'"')).trim().split(' ')[0]
    const build = project.split('\n').find(line=>line.includes('fileRef = '+ref)).trim().split(' ')[0]
    assert.ok(project.split('\n').some(line=>line.includes('files = (') && line.includes(build)))
  }
  assert.match(readFileSync(new URL('Info.plist',app),'utf8'),/UIAppFonts[\s\S]*GoogleSans.ttf/)
  assert.equal(readFileSync(new URL('OneDesign.swift',app),'utf8').match(/var weight:/g).length,1)
})
