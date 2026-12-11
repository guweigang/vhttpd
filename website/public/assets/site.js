const english = document.documentElement.lang === 'en'
const pipelineSwitch = document.querySelector('.pipeline-switch')

if (pipelineSwitch) {
  const buttons = Array.from(pipelineSwitch.querySelectorAll('[data-pipeline]'))
  const examples = Array.from(document.querySelectorAll('[data-pipeline-example]'))

  function selectPipeline(key) {
    for (const button of buttons) {
      button.setAttribute('aria-pressed', String(button.dataset.pipeline === key))
    }
    for (const example of examples) {
      example.hidden = example.dataset.pipelineExample !== key
    }
  }

  for (const button of buttons) {
    button.addEventListener('click', () => selectPipeline(button.dataset.pipeline))
  }
  selectPipeline(buttons[0].dataset.pipeline)
  pipelineSwitch.hidden = false
}

const filters = document.querySelector('.filters')

if (filters) {
  const filterButtons = Array.from(filters.querySelectorAll('button'))
  const apps = Array.from(document.querySelectorAll('.catalog [data-kind]'))
  const status = document.querySelector('.filter-status')

  for (const button of filterButtons) {
    button.addEventListener('click', () => {
      for (const other of filterButtons) {
        other.setAttribute('aria-pressed', String(other === button))
      }

      const filter = button.dataset.filter
      for (const app of apps) {
        app.hidden = filter !== 'all' && app.dataset.kind !== filter
      }
      const count = apps.filter(app => !app.hidden).length
      const noun = count === 1 ? 'app' : 'apps'
      status.textContent = english ? `Showing ${count} ${noun}` : `显示 ${count} 个应用`
    })
  }
  filters.hidden = false
}

const copyButton = document.querySelector('[data-copy]')

if (copyButton && navigator.clipboard) {
  const target = document.getElementById(copyButton.dataset.copy)
  const status = document.querySelector('.copy-status')

  copyButton.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(target.textContent)
      status.textContent = english ? 'Commands copied' : '已复制命令'
    } catch {
      status.textContent = english ? 'Could not copy. Select and copy the commands manually.' : '复制失败，请选中命令后手动复制'
    }
  })
  copyButton.hidden = false
}
