export const lights = {
  coral: '#F28B7D', sky: '#82B8F5', lime: '#BBD46E', cyan: '#5EC6D0', sand: '#E6BC7E',
  pink: '#F191BE', periwinkle: '#9EA0F6', cream: '#EAE4D6', mint: '#72D4B2', lilac: '#C89CF0'
}
const shapes = ['round', 'squircle', 'capsule', 'pill', 'triangle', 'hexagon',
  'drop', 'diamond', 'dome', 'egg', 'shield', 'pentagon']

// Match AgentCharacter.drawn, including the tie order for a crowded space.
export function character(name, taken) {
  const hash = new TextEncoder().encode(name).reduce((h, byte) =>
    BigInt.asUintN(64, (h ^ BigInt(byte)) * 0x100000001b3n), 0xcbf29ce484222325n)
  const rotate = (values, n) => values.map((_, i) => values[(i + Number(n % BigInt(values.length))) % values.length])
  const colors = rotate(Object.keys(lights), hash / BigInt(shapes.length))
  const candidates = rotate(shapes, hash).flatMap(shape => colors.map(light => ({ shape, light })))
  const rank = face => [
    Number(taken.some(other => other.shape === face.shape && other.light === face.light)),
    taken.filter(other => other.shape === face.shape).length,
    taken.filter(other => other.light === face.light).length
  ]
  return candidates.map(face => ({ face, rank: rank(face) })).sort(({ rank: a }, { rank: b }) =>
    a[0] - b[0] || a[1] - b[1] || a[2] - b[2])[0].face
}

