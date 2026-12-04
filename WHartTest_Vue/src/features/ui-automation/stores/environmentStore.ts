import { defineStore } from 'pinia';
import { computed, ref } from 'vue';
import { envConfigApi } from '../api';
import type { UiEnvironmentConfig } from '../types';
import { extractListData } from '../types';

const ENVIRONMENT_STORAGE_KEY = 'ui_testing_selected_environments';

export const useUiEnvironmentStore = defineStore('uiEnvironment', () => {
  const environments = ref<UiEnvironmentConfig[]>([]);
  const currentEnvironmentId = ref<number | null>(null);
  const activeProjectId = ref<number | null>(null);
  const loading = ref(false);

  const loadSavedEnvironmentMap = (): Record<string, number> => {
    try {
      const raw = localStorage.getItem(ENVIRONMENT_STORAGE_KEY);
      if (!raw) return {};
      const parsed = JSON.parse(raw);
      return parsed && typeof parsed === 'object' ? parsed : {};
    } catch (error) {
      console.warn('读取 UI 环境配置失败:', error);
      return {};
    }
  };

  const saveEnvironmentMap = (environmentMap: Record<string, number>) => {
    try {
      localStorage.setItem(ENVIRONMENT_STORAGE_KEY, JSON.stringify(environmentMap));
    } catch (error) {
      console.warn('保存 UI 环境配置失败:', error);
    }
  };

  const getSavedEnvironmentId = (projectId: number): number | null => {
    const saved = Number(loadSavedEnvironmentMap()[String(projectId)]);
    return Number.isInteger(saved) && saved > 0 ? saved : null;
  };

  const saveEnvironmentId = (projectId: number, environmentId: number | null) => {
    const environmentMap = loadSavedEnvironmentMap();
    if (environmentId === null) {
      delete environmentMap[String(projectId)];
    } else {
      environmentMap[String(projectId)] = environmentId;
    }
    saveEnvironmentMap(environmentMap);
  };

  const currentEnvironment = computed(() =>
    environments.value.find((env) => env.id === currentEnvironmentId.value) ?? null,
  );

  const environmentOptions = computed(() =>
    environments.value.map((env) => ({
      label: env.base_url ? `${env.name}（${env.base_url}）` : env.name,
      value: env.id,
    })),
  );

  async function fetchEnvironments(projectId: number) {
    const projectChanged = activeProjectId.value !== projectId;
    activeProjectId.value = projectId;
    loading.value = true;
    try {
      const res = await envConfigApi.list({ project: projectId });
      environments.value = extractListData<UiEnvironmentConfig>(res);
      const validIds = new Set(environments.value.map((env) => env.id));
      const canKeepSelection = !projectChanged
        && currentEnvironmentId.value !== null
        && validIds.has(currentEnvironmentId.value);

      if (canKeepSelection && currentEnvironmentId.value !== null) {
        saveEnvironmentId(projectId, currentEnvironmentId.value);
      } else {
        const savedId = getSavedEnvironmentId(projectId);
        const nextId = savedId !== null && validIds.has(savedId)
          ? savedId
          : (environments.value.find((env) => env.is_default)?.id ?? environments.value[0]?.id ?? null);
        currentEnvironmentId.value = nextId;
        if (nextId !== null) saveEnvironmentId(projectId, nextId);
      }
    } catch (error) {
      environments.value = [];
      currentEnvironmentId.value = null;
    } finally {
      loading.value = false;
    }
  }

  function setCurrentEnvironment(id: number | null) {
    currentEnvironmentId.value = id;
    if (activeProjectId.value !== null) {
      saveEnvironmentId(activeProjectId.value, id);
    }
  }

  function $reset() {
    environments.value = [];
    currentEnvironmentId.value = null;
    activeProjectId.value = null;
    loading.value = false;
  }

  return {
    environments,
    currentEnvironmentId,
    currentEnvironment,
    environmentOptions,
    loading,
    fetchEnvironments,
    setCurrentEnvironment,
    $reset,
  };
});
