import { readFile } from 'node:fs/promises'
import vm from 'node:vm'
import ts from 'typescript'
import { compileScript, compileTemplate, parse } from 'vue/compiler-sfc'
import { createRenderer, h, toRaw } from 'vue'

// Vue asks which document a text field is in while it changes the text.
globalThis.Document ??= class {}
globalThis.ShadowRoot ??= class {}

// Nodes are plain objects: props and listeners are recorded, and `contains`
// and `getRootNode` follow the parent chain like their DOM counterparts.
export function createTestNode(fields) {
  const listeners = new Map()
  const node = {
    props: {},
    style: {},
    addEventListener(type, listener) {
      if (!listeners.has(type)) listeners.set(type, new Set())
      listeners.get(type).add(listener)
    },
    removeEventListener(type, listener) {
      listeners.get(type)?.delete(listener)
    },
    dispatchEvent(event) {
      for (const listener of listeners.get(event.type) || []) listener.call(this, event)
    },
    focus() {},
    select() {},
    querySelector: () => null,
    querySelectorAll: () => [],
    contains(other) {
      // A template ref holds a reactive proxy of the node, so compare raw objects.
      const self = toRaw(this)
      for (let current = toRaw(other); current; current = toRaw(current.parent)) {
        if (current === self) return true
      }
      return false
    },
    getRootNode() {
      let current = toRaw(this)
      while (current.parent) current = toRaw(current.parent)
      return current
    },
    ...fields
  }
  // Every node leads to the whole page. A failed `assert.equal` prints both sides in full, so an
  // enumerable link would make it write the page out over and over until memory runs out.
  return Object.defineProperties(node, {
    children: { value: node.children ?? [], writable: true },
    parent: { value: null, writable: true },
    parentElement: { get: () => node.parent }
  })
}

// A renderer over test nodes, so components run their real setup, template
// and lifecycle without a browser. Dialogs render into `body`. Every element gets
// the `layout`, sizes that a browser would have measured.
export function createTestRenderer(layout = {}) {
  const body = createTestNode({ tag: 'body' })
  const connect = (node, connected) => {
    if (node.isConnected === connected) return
    node.isConnected = connected
    for (const child of node.children) connect(child, connected)
  }
  const renderer = createRenderer({
    querySelector: selector => selector === 'body' ? body : null,
    createElement: tag => Object.defineProperties(
      createTestNode({ tag, isConnected: false }), Object.getOwnPropertyDescriptors(layout)
    ),
    createText: text => createTestNode({ text }),
    createComment: text => createTestNode({ comment: text }),
    insert(child, parent, anchor) {
      // Like in the DOM, a node that is inserted elsewhere moves.
      if (child.parent) child.parent.children = child.parent.children.filter(item => item !== child)
      child.parent = parent
      const index = anchor ? parent.children.indexOf(anchor) : -1
      if (index >= 0) parent.children.splice(index, 0, child)
      else parent.children.push(child)
      connect(child, parent.isConnected !== false)
    },
    remove(child) {
      const { parent } = child
      if (!parent) return
      parent.children = parent.children.filter(item => item !== child)
      child.parent = null
      connect(child, false)
      for (let at = parent; at; at = at.parent) at.lost?.(child)
    },
    setText(target, text) { target.text = text },
    setElementText(target, text) { target.children = []; target.text = text },
    parentNode: target => target.parent,
    nextSibling(target) {
      const siblings = target.parent?.children || []
      return siblings[siblings.indexOf(target) + 1] || null
    },
    patchProp(target, key, _previous, next) { target.props[key] = next }
  })
  return { ...renderer, body }
}

export function findNodes(root, predicate, found = []) {
  if (predicate(root)) found.push(root)
  for (const child of root.children || []) findNodes(child, predicate, found)
  return found
}

/** The text a person reads in a node, like `textContent`. */
export function textOf(target) {
  return [target.text || '', ...(target.children || []).map(textOf)].join('')
}

export function hasClass(target, name) {
  return String(target.props?.class || '').split(/\s+/).includes(name)
}

/** Runs a composable inside a mounted component so lifecycle hooks register. */
export function withSetup(composable, { plugins = [] } = {}) {
  let result
  const app = createTestRenderer().createApp({
    setup() {
      result = composable()
      return () => null
    }
  })
  for (const plugin of plugins) app.use(plugin)
  app.mount(createTestNode())
  return { result, app, unmount: () => app.unmount() }
}

// Child .vue components and transitions render only their default slot, so such
// a wrapper stays transparent; icon components render nothing.
const passThrough = { inheritAttrs: false, setup: (_props, { slots }) => () => slots.default?.() }

/** Renders every slot, where a wrapper's named slots matter to the test. */
export const renderAllSlots = {
  inheritAttrs: false,
  setup: (_props, { slots }) => () => h('div', Object.values(slots).map(slot => slot()))
}

// Nothing is laid out here, so nothing changes its size by itself.
class ResizeObserver {
  observe() {}
  disconnect() {}
}

/** Runs a compiled module and returns its `result`; imports resolve as described above. */
async function evaluateModule(code, result, url, { globals = {}, components = {} }) {
  const ast = ts.createSourceFile('component.ts', code, ts.ScriptTarget.Latest, true)
  const bindings = { ResizeObserver, lazyComponent: specifier => components[specifier] || passThrough, ...globals }
  for (const node of ast.statements.filter(ts.isImportDeclaration)) {
    const clause = node.importClause
    if (!clause || clause.isTypeOnly) continue
    const specifier = node.moduleSpecifier.text
    let module
    if (specifier.endsWith('.vue')) module = { default: components[specifier] || passThrough }
    else if (specifier === '@lucide/vue') module = new Proxy({}, { get: () => ({ render: () => null }) })
    else if (specifier === 'vue') module = { ...await import('vue'), Transition: passThrough, TransitionGroup: passThrough }
    else if (specifier.startsWith('.')) module = await import(new URL(`${specifier}.ts`, url).href)
    else module = await import(specifier)
    if (clause.name) bindings[clause.name.text] = module.default
    for (const item of clause.namedBindings?.elements || []) {
      if (!item.isTypeOnly) bindings[item.name.text] = module[item.propertyName?.text || item.name.text]
    }
  }
  const body = ast.statements
    .filter(node => !ts.isImportDeclaration(node))
    .map(node => node.getText(ast).replace(/^export /, ''))
    .join('\n')
    // A script, unlike a module, has no `import.meta` and no `import()`.
    .replaceAll('import.meta.env', '({ DEV: true })')
    .replace(/\bimport\(('[^']+\.vue')\)/g, 'Promise.resolve(lazyComponent($1))')
  return vm.runInNewContext(
    `${ts.transpileModule(body, {
      compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.ESNext }
    }).outputText}\n${result}`,
    bindings
  )
}

/**
 * Compiles a production SFC (script setup and template) into a component.
 * `globals` supplies browser objects the setup reads, such as `document`.
 * `exposeSetup` keeps the script's bindings readable as the instance's `setupState`.
 */
export async function loadComponent(url, { exposeSetup = false, ...options } = {}) {
  const { descriptor } = parse(await readFile(url, 'utf8'))
  const script = compileScript(descriptor, {
    id: url.pathname,
    inlineTemplate: !exposeSetup,
    genDefaultAs: '__component'
  })
  const component = await evaluateModule(script.content, '__component', url, options)
  if (exposeSetup) {
    const template = compileTemplate({
      id: url.pathname,
      filename: url.pathname,
      source: descriptor.template.content,
      compilerOptions: { bindingMetadata: script.bindings }
    })
    component.render = await evaluateModule(template.code, 'render', url, options)
  }
  return component
}

export function mountComponent(component, { slots = {}, props = {}, plugins = [] } = {}) {
  const container = createTestNode()
  const { body, createApp } = createTestRenderer()
  const app = createApp({ render: () => h(component, props, slots) })
  for (const plugin of plugins) app.use(plugin)
  app.mount(container)
  return { app, container, body, unmount: () => app.unmount() }
}
