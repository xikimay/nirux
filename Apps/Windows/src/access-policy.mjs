export function loginTeam(server, redirect) {
  const target = URL.parse(redirect)
  if (target && /^https:\/\/[a-z0-9-]+\.cloudflareaccess\.com$/.test(target.origin) &&
      !target.username && !target.password && !target.hash &&
      target.pathname === '/cdn-cgi/access/login/' + new URL(server).hostname &&
      redirect.split('?')[0] === target.origin + target.pathname) return target.origin
}

export function loginRequest(server, team, url, method, resourceType) {
  const target = URL.parse(url)
  if (!target || target.username || target.password || target.protocol !== 'https:') return false
  if (url === server + '/pc/start') return resourceType === 'mainFrame' && method === 'GET'
  if (!team || ![server, team].includes(target.origin) || !['GET', 'POST'].includes(method)) return false
  if (target.origin === server) return target.pathname === '/cdn-cgi/access/authorized'
  return target.pathname.startsWith('/cdn-cgi/access/') && !/%|\\|\/\//.test(target.pathname)
}
