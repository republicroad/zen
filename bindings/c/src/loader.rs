use std::ffi::{c_char, CString};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use anyhow::anyhow;

use zen_engine::loader::{
    CachedLoader, DecisionLoader, DynamicLoader, LoaderConfig, LoaderError, LoaderResponse,
    NoopLoader,
};
use zen_engine::model::DecisionContent;

use crate::error::ZenError;
use crate::helper::safe_str_from_ptr;
use crate::languages::native::NativeDecisionLoader;

#[derive(Debug)]
pub(crate) enum DynamicDecisionLoader {
    Noop(NoopLoader),
    Native(NativeDecisionLoader),
    Config(DynamicLoader),
    #[cfg(feature = "go")]
    Go(crate::languages::go::GoDecisionLoader),
}

impl Default for DynamicDecisionLoader {
    fn default() -> Self {
        Self::Noop(Default::default())
    }
}

impl DynamicDecisionLoader {
    /// 转换为引擎可用的 DynamicLoader。
    /// 宿主回调型 loader（Native 函数指针 / Go CGO，典型为 DB/服务后端）包一层
    /// CachedLoader：子图（decisionNode）与重复求值只做一次「反序列化 + 编译」，
    /// 之后走进程内缓存；Noop 无缓存意义；Config 已是 static(zip 物化)/fs 自管，保持原样。
    pub(crate) fn into_dynamic_loader(self) -> DynamicLoader {
        match self {
            DynamicDecisionLoader::Noop(loader) => Arc::new(loader),
            DynamicDecisionLoader::Native(loader) => {
                let inner: DynamicLoader = Arc::new(loader);
                Arc::new(CachedLoader::from(inner))
            }
            DynamicDecisionLoader::Config(loader) => loader,
            #[cfg(feature = "go")]
            DynamicDecisionLoader::Go(loader) => {
                let inner: DynamicLoader = Arc::new(loader);
                Arc::new(CachedLoader::from(inner))
            }
        }
    }
}

impl DecisionLoader for DynamicDecisionLoader {
    fn load<'a>(
        &'a self,
        key: &'a str,
    ) -> Pin<Box<dyn Future<Output = LoaderResponse> + Send + 'a>> {
        Box::pin(async move {
            match self {
                DynamicDecisionLoader::Noop(loader) => loader.load(key).await,
                DynamicDecisionLoader::Native(loader) => loader.load(key).await,
                DynamicDecisionLoader::Config(loader) => loader.load(key).await,
                #[cfg(feature = "go")]
                DynamicDecisionLoader::Go(loader) => loader.load(key).await,
            }
        })
    }
}

#[allow(dead_code)]
#[repr(C)]
pub enum ZenLoaderConfigKind {
    Static,
    Filesystem,
    Zip,
}

#[repr(C)]
pub struct ZenEngineLoaderConfig {
    pub(crate) kind: ZenLoaderConfigKind,
    pub(crate) content: *const c_char,
    pub(crate) bytes: *const u8,
    pub(crate) bytes_len: usize,
}

impl ZenEngineLoaderConfig {
    pub(crate) fn to_dynamic_loader(&self) -> Result<DynamicLoader, ZenError> {
        let config = match self.kind {
            ZenLoaderConfigKind::Static => {
                let content = safe_str_from_ptr(self.content).ok_or(ZenError::InvalidArgument)?;
                LoaderConfig::Static {
                    content: serde_json::from_str(content)
                        .map_err(|_| ZenError::JsonDeserializationFailed)?,
                }
            }
            ZenLoaderConfigKind::Filesystem => {
                let path = safe_str_from_ptr(self.content).ok_or(ZenError::InvalidArgument)?;
                LoaderConfig::Filesystem {
                    path: path.to_string(),
                }
            }
            ZenLoaderConfigKind::Zip => {
                if self.bytes.is_null() {
                    return Err(ZenError::InvalidArgument);
                }

                let bytes =
                    unsafe { std::slice::from_raw_parts(self.bytes, self.bytes_len) }.to_vec();
                LoaderConfig::Zip { bytes }
            }
        };

        config
            .into_loader()
            .map_err(|e| ZenError::LoaderConfigError {
                message: e.to_string(),
            })
    }
}

#[repr(C)]
pub struct ZenDecisionLoaderResult {
    content: *mut c_char,
    error: *mut c_char,
}

impl ZenDecisionLoaderResult {
    pub fn into_loader_response(self, key: &str) -> LoaderResponse {
        let maybe_error = match self.error.is_null() {
            false => Some(unsafe { CString::from_raw(self.error) }),
            true => None,
        };

        if let Some(c_error) = maybe_error {
            return Err(LoaderError::Internal {
                key: key.to_string(),
                source: anyhow!(c_error.to_string_lossy().to_string()),
            }
            .into());
        }

        let maybe_content = match self.content.is_null() {
            false => Some(unsafe { CString::from_raw(self.content) }),
            true => None,
        };

        // If both pointers are null, we are treating it as not found
        let Some(c_content) = maybe_content else {
            return Err(LoaderError::NotFound(key.to_string()).into());
        };

        let decision_content: DecisionContent = serde_json::from_slice(c_content.to_bytes())
            .map_err(|e| LoaderError::Internal {
                key: key.to_string(),
                source: anyhow!(e),
            })?;

        Ok(Arc::new(decision_content))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zen_engine::loader::MemoryLoader;

    extern "C" fn noop_loader_callback(_: *const c_char) -> ZenDecisionLoaderResult {
        ZenDecisionLoaderResult {
            content: std::ptr::null_mut(),
            error: std::ptr::null_mut(),
        }
    }

    #[test]
    fn native_loader_is_wrapped_with_content_cache() {
        let loader = DynamicDecisionLoader::Native(NativeDecisionLoader::new(noop_loader_callback));
        let dynamic = loader.into_dynamic_loader();

        assert!(
            dynamic.as_ref().downcast_ref::<CachedLoader>().is_some(),
            "Native loader 应被 CachedLoader 包裹"
        );
    }

    #[cfg(feature = "go")]
    #[test]
    fn go_loader_is_wrapped_with_content_cache() {
        let loader = DynamicDecisionLoader::Go(crate::languages::go::GoDecisionLoader::default());
        let dynamic = loader.into_dynamic_loader();

        assert!(
            dynamic.as_ref().downcast_ref::<CachedLoader>().is_some(),
            "Go loader 应被 CachedLoader 包裹"
        );
    }

    #[test]
    fn config_loader_passes_through_unwrapped() {
        let loader = DynamicDecisionLoader::Config(Arc::new(MemoryLoader::default()));
        let dynamic = loader.into_dynamic_loader();

        assert!(
            dynamic.as_ref().downcast_ref::<CachedLoader>().is_none(),
            "Config loader（static/zip 已物化、fs 自管）不应二次包裹"
        );
        assert!(dynamic.as_ref().downcast_ref::<MemoryLoader>().is_some());
    }
}
