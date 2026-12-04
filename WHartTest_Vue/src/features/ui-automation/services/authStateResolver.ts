import { authStateApi } from '../api'
import { extractListData, extractResponseData } from '../types'
import type { UiAuthState } from '../types'

export interface AuthStateResolution {
  id?: number
  warning?: string
}

/**
 * 把步骤绑定的登录态映射到目标环境。
 * 同环境直接复用；跨环境按登录标识 identity（兼容历史 name）查找目标环境的启用登录态。
 */
export const resolveAuthStateForEnvironment = async (
  boundAuthId: number | null | undefined,
  envConfigId: number | null | undefined,
): Promise<AuthStateResolution> => {
  if (!boundAuthId) return {}
  if (!envConfigId) return { id: boundAuthId }

  try {
    const bound = extractResponseData<UiAuthState>(await authStateApi.get(boundAuthId))
    if (!bound?.id) return {}
    if (bound.env_config === envConfigId) return { id: bound.id }

    const identity = (bound.identity || bound.name || '').trim()
    const items = extractListData<UiAuthState>(
      await authStateApi.list({ env_config: envConfigId })
    ).filter((item) => item.is_active !== false)
    const matched = items.find((item) => (item.identity || item.name || '').trim() === identity)
      || items.find((item) => item.name === identity)
    if (matched?.id) return { id: matched.id }

    return {
      warning: `当前环境未找到登录标识为“${identity || bound.name}”的登录态，请先在该环境配置相同登录标识的登录态`,
    }
  } catch {
    return {}
  }
}
