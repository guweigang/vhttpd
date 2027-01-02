// Only copied into Meetup developer previews. Never send device coordinates to a POI API.
const samples = [
  {id:'gray-cafe',name:'测试咖啡馆',address:'灰度测试地点 A',latitude:39.9959,longitude:116.1873,category:'美食:咖啡厅'},
  {id:'gray-food',name:'测试餐厅',address:'灰度测试地点 B',latitude:39.997,longitude:116.189,category:'美食:餐厅'},
  {id:'gray-park',name:'测试公园',address:'灰度测试地点 C',latitude:39.994,longitude:116.186,category:'休闲娱乐:公园'}
]
function places(keyword = '') {
  return samples.filter(p => (p.name+p.category+p.address).includes(keyword.trim())).map(p=>({...p}))
}
function adopt(page,item) {
  page.onAdoptLocation({detail:{item}})
}
function choose(page) {
  const fail = e => {
    if (!/cancel/i.test(e?.errMsg || '')) wx.showToast({title:'地图不可用，可选测试地点',icon:'none'})
  }
  if (typeof wx.chooseLocation !== 'function') return fail()
  try {
    wx.chooseLocation({
      success: item => {
        if (!Number.isFinite(item.latitude) || !Number.isFinite(item.longitude)) return fail()
        adopt(page,{...item,name:item.name || item.address || '地图选点'})
      },
      fail
    })
  } catch (e) { fail(e) }
}
module.exports={places,choose,useSample:page=>adopt(page,places()[0])}
