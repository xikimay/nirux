import { lights } from '../src/character.mjs'

export const $ = selector => document.querySelector(selector)
export function node(tag, text, className) {
  const item = document.createElement(tag)
  if (text !== undefined) item.textContent = text
  if (className) item.className = className
  return item
}

export function button(text, click, className) {
  const item = node('button', text, className)
  item.type = 'button'
  item.onclick = click
  return item
}

let hide
export function notice(text) {
  const view = $('#notice')
  view.textContent = text
  view.showPopover()
  clearTimeout(hide)
  hide = setTimeout(() => view.hidePopover(), 6500)
}

export async function call(...args) {
  const { value, error } = await window.nirux.call(...args)
  if (error) throw new Error(error)
  return value
}

export function form(selector, submit) {
  const form = $(selector)
  form.onsubmit = async event => {
    event.preventDefault()
    const submitter = event.submitter || form.querySelector('button:last-child')
    if (submitter.disabled) return
    submitter.disabled = true
    try { await submit(Object.fromEntries(new FormData(form))) }
    finally { submitter.disabled = false }
  }
}

const shapes = {
  round: ['M16 3.5a12.5 12.5 0 1 1 0 25a12.5 12.5 0 1 1 0-25', 16.5],
  squircle: ['M12 4h8q8 0 8 8v8q0 8-8 8h-8q-8 0-8-8v-8q0-8 8-8', 16.5],
  capsule: ['M6.5 12a9.5 9.5 0 0 1 19 0v8a9.5 9.5 0 0 1-19 0Z', 15.5],
  pill: ['M12 6.5h8a9.5 9.5 0 0 1 0 19h-8a9.5 9.5 0 0 1 0-19', 16],
  triangle: ['M13 5Q16 0 19 5L29 22Q31 26 26 26H6Q1 26 3 22Z', 19.5],
  hexagon: ['M13 5Q16 3 19 5L28 10V22L16 29L4 22V10Z', 16.4],
  drop: ['M16 2.4Q27.5 12 27.5 19a11.5 11.5 0 1 1-23 0Q4.5 12 16 2.4', 19.2],
  diamond: ['M14 4Q16 2 18 4L28 14Q30 16 28 18L18 28Q16 30 14 28L4 18Q2 16 4 14Z', 16.2],
  dome: ['M4 20a12 12 0 0 1 24 0v4q0 3-3 3H7q-3 0-3-3Z', 18.5],
  egg: ['M16 3C30 3 31 28 16 28S2 3 16 3', 18],
  shield: ['M4 6Q16 0 28 6Q28 24 16 29Q4 24 4 6', 13.5],
  pentagon: ['M16 3L29 12L24 28H8L3 12Z', 16.8]
}

export function avatar(face) {
  const [path, y] = Object.hasOwn(shapes, face?.shape) ? shapes[face.shape] : shapes.round
  const color = Object.hasOwn(lights, face?.light) ? lights[face.light] : lights.sky
  const image = node('img', undefined, 'avatar')
  image.alt = ''
  const svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">' +
    '<radialGradient id="g" cx=".5" cy=".8" r=".8"><stop stop-color="' + color +
    '"/><stop offset=".76" stop-color="' + color + '" stop-opacity=".45"/><stop offset="1" stop-color="#fff" stop-opacity=".7"/></radialGradient>' +
    '<path d="' + path + '" fill="url(#g)" stroke="' + color + '" stroke-width="1.3"/>' +
    [11.6, 20.4].map(x => '<circle fill="#101620" r="1.9" cx="' + x + '" cy="' + y + '"/>').join('') + '</svg>'
  image.src = 'data:image/svg+xml,' + encodeURIComponent(svg)
  return image
}

export const machine = row => row.owner === 'cloud' ? 'Cloud' : row.here ? 'This PC' : 'Remote desktop'
export const status = value => ({ working: 'Working', 'needs-you': 'Needs you', idle: 'Idle', stopped: 'Stopped' })[value] || 'Unknown'
export function heading(selector, face, title, detail, ...buttons) {
  const text = node('div')
  text.append(node('strong', title), node('small', detail))
  $(selector).replaceChildren(...(face ? [avatar(face)] : []), text, ...buttons)
}

