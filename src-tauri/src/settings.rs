//! Windows settings and install identity shared with MinioDropLink v0.4.0.
use std::{
    env,
    ffi::{OsStr, OsString},
    fs::{self, OpenOptions},
    io::{self, Read, Write},
    mem::{size_of, zeroed},
    os::windows::{ffi::{OsStrExt, OsStringExt}, fs::{MetadataExt, OpenOptionsExt}},
    path::{Path, PathBuf},
    ptr::{null, null_mut},
};

use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::{Deserialize, Serialize};
use url::Url;
use uuid::Uuid;
use windows_sys::Win32::{
    Foundation::{CloseHandle, LocalFree, HANDLE, ERROR_ALREADY_EXISTS, ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND, ERROR_SUCCESS,
        WAIT_ABANDONED, WAIT_OBJECT_0, WAIT_TIMEOUT},
    Globalization::{CompareStringOrdinal, CSTR_EQUAL},
    Security::{
        Authorization::{ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1},
        GetTokenInformation, TokenUser, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER,
    },
    Security::Cryptography::{CryptProtectData, CryptUnprotectData, CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN},
    Storage::FileSystem::{CreateDirectoryW, GetDriveTypeW, MoveFileExW, ReplaceFileW, FILE_ATTRIBUTE_REPARSE_POINT,
        FILE_FLAG_OPEN_REPARSE_POINT, MOVEFILE_WRITE_THROUGH},
    System::Registry::{RegCloseKey, RegCreateKeyExW, RegDeleteValueW, RegGetValueW, RegOpenKeyExW, RegSetValueExW, HKEY,
        HKEY_CURRENT_USER, KEY_SET_VALUE, REG_SZ, RRF_NOEXPAND, RRF_RT_REG_SZ},
    System::Threading::{CreateMutexW, GetCurrentProcess, OpenProcessToken, ReleaseMutex, WaitForSingleObject},
};
use zeroize::{Zeroize, Zeroizing};

const MAX_CONFIG: usize = 1024 * 1024;
const MAX_LEGACY: usize = 65_536;
const MAX_TEMPLATES: usize = 50;
const TEMPLATES_FILE: &str = "templates.dat";
const LEGACY_FILE: &str = "settings.json";
const INSTALL_KEY: &str = r"Software\MinioDropLink";
const INNO_INSTALL_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Uninstall\{E084215C-7B2B-4681-9D43-EA36D19456F1}_is1";
const INSTALL_EXE: &str = "MinioDropLink.exe";
const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_NAME: &str = "MinioDropLink";
const INSTALL_MUTEX: &str = r"Local\MinioDropLinkInstallBlock";

const BAD_SETTINGS: &str = "上传模板无法读取或与当前 Windows 用户不匹配。原配置未更改。";
const WRITE_SETTINGS: &str = "无法保存上传模板。原配置未更改。";
const BAD_INSTALL_PATH: &str = "登录启动仅支持安装版。";

#[derive(Clone)]
pub struct Profile {
    pub upload: String,
    pub download: String,
    pub access: String,
    pub secret: String,
    pub bucket: String,
    pub prefix: String,
    pub expiry: Option<String>,
}

impl Drop for Profile {
    fn drop(&mut self) {
        self.access.zeroize();
        self.secret.zeroize();
    }
}

impl Profile {
    pub fn normalized(mut self) -> Result<Self, String> {
        self.upload = endpoint(&self.upload, false)?;
        self.download = endpoint(&self.download, true)?;
        if !(3..=128).contains(&self.access.len())
            || !self.access.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.+-".contains(&b))
            || self.secret.is_empty()
            || self.secret.encode_utf16().count() > 512
            || self.secret.contains(':')
            || self.secret.chars().any(char::is_control)
        {
            return Err("请填写有效的访问密钥及秘密密钥；不支持 STS 或含冒号的秘密密钥。".into());
        }
        self.bucket = self.bucket.trim().to_owned();
        let b = self.bucket.as_bytes();
        let lower_or_num = |x: u8| x.is_ascii_lowercase() || x.is_ascii_digit();
        let numerical = self.bucket.split('.').collect::<Vec<_>>();
        if !(3..=63).contains(&b.len())
            || !lower_or_num(b[0])
            || !lower_or_num(b[b.len() - 1])
            || !b.iter().all(|&x| lower_or_num(x) || b".-".contains(&x))
            || self.bucket.contains("..")
            || (numerical.len() == 4
                && numerical.iter().all(|part| !part.is_empty() && part.bytes().all(|x| x.is_ascii_digit())))
        {
            return Err("请输入有效的 S3 Bucket 名称。".into());
        }
        self.prefix = self.prefix.trim().trim_matches('/').to_owned();
        if !self.prefix.is_empty()
            && (self.prefix.len() > 700
                || self.prefix.split('/').any(|p| {
                    p.is_empty() || p == "." || p == ".."
                        || p.chars().any(|c| c.is_control() || matches!(c, '\\' | ':' | '?' | '#'))
                }))
        {
            return Err("请输入有效的对象前缀，以 / 分隔且不能含空路径、点路径或保留字符。".into());
        }
        self.expiry = crate::engine::normalize_expiry(self.expiry.as_deref())?;
        Ok(self)
    }
}

fn endpoint(input: &str, download: bool) -> Result<String, String> {
    let bad = || {
        if download {
            "下载链接地址须为 HTTP(S) S3 入口，只填协议、域名和可选端口。".to_owned()
        } else {
            "上传地址须为 HTTP(S) S3 入口，只填协议、域名和可选端口。".to_owned()
        }
    };
    let raw = input.trim();
    let (_, tail) = raw.split_once("://").ok_or_else(bad)?;
    // Reject user info, non-root paths and backslashes before URL normalization.
    let authority = tail.strip_suffix('/').unwrap_or(tail);
    if authority.contains(['/', '@', '?', '#']) || raw.contains('\\') || raw.chars().any(char::is_control) {
        return Err(bad());
    }
    let url = Url::parse(raw).map_err(|_| bad())?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(bad());
    }
    Ok(url.origin().ascii_serialization())
}

#[derive(Clone, Copy, Default, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CloseBehavior {
    #[default]
    Ask,
    Exit,
    Background,
}

#[derive(Clone, Copy, Default, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Theme {
    #[default]
    System,
    Light,
    Dark,
}

#[derive(Clone)]
pub struct Template {
    pub template_id: String,
    pub name: String,
    pub profile: Profile,
}

#[derive(Clone)]
pub struct Settings {
    pub selected_template: Option<String>,
    pub explorer_default_template_id: Option<String>,
    pub close_behavior: CloseBehavior,
    pub theme: Theme,
    pub always_on_top: bool,
    pub templates: Vec<Template>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SettingsView {
    pub selected_template: Option<String>,
    pub explorer_default_template_id: Option<String>,
    pub close_behavior: CloseBehavior,
    pub theme: Theme,
    pub always_on_top: bool,
    pub templates: Vec<TemplateView>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TemplateView {
    pub template_id: String,
    pub name: String,
    pub upload: String,
    pub download: String,
    pub credentials_saved: bool,
    pub bucket: String,
    pub prefix: String,
    pub expiry: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TemplateInput {
    #[serde(default)]
    pub template_id: Option<String>,
    pub name: String,
    pub upload: String,
    pub download: String,
    pub access: Option<String>,
    pub secret: Option<String>,
    pub bucket: String,
    #[serde(default)]
    pub prefix: String,
    pub expiry: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct DiskBook {
    version: u32,
    selected_template: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    explorer_default_template_id: Option<String>,
    #[serde(default)]
    close_behavior: i32,
    #[serde(default)]
    theme: i32,
    #[serde(default)]
    always_on_top: bool,
    templates: Vec<DiskTemplate>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct DiskTemplate {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    template_id: Option<String>,
    name: String,
    profile: DiskProfile,
}

#[derive(Serialize, Deserialize, Default)]
#[serde(rename_all = "PascalCase")]
struct DiskProfile {
    upload: String,
    download: String,
    access: String,
    secret: String,
    bucket: String,
    prefix: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expiry: Option<String>,
}

impl Drop for DiskProfile {
    fn drop(&mut self) {
        self.access.zeroize();
        self.secret.zeroize();
    }
}

impl From<&Profile> for DiskProfile {
    fn from(p: &Profile) -> Self {
        Self {
            upload: p.upload.clone(), download: p.download.clone(), access: p.access.clone(),
            secret: p.secret.clone(), bucket: p.bucket.clone(), prefix: Some(p.prefix.clone()), expiry: p.expiry.clone(),
        }
    }
}

impl DiskProfile {
    fn take_profile(mut self) -> Result<Profile, String> {
        Profile {
            upload: std::mem::take(&mut self.upload), download: std::mem::take(&mut self.download),
            access: std::mem::take(&mut self.access), secret: std::mem::take(&mut self.secret),
            bucket: std::mem::take(&mut self.bucket), prefix: self.prefix.take().unwrap_or_default(), expiry: self.expiry.take(),
        }.normalized()
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct LegacySettings {
    upload: String,
    download: String,
    bucket: String,
    prefix: Option<String>,
    credential_data: String,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            selected_template: None,
            explorer_default_template_id: None,
            close_behavior: CloseBehavior::Ask,
            theme: Theme::System,
            always_on_top: false,
            templates: Vec::new(),
        }
    }
}

impl Settings {
    pub fn load() -> Result<Self, String> {
        Self::load_at(&data_root()?).map_err(|_| BAD_SETTINGS.to_owned())
    }

    fn load_at(root: &Path) -> Result<Self, String> {
        verify_optional_directory(root).map_err(|_| BAD_SETTINGS.to_owned())?;
        if let Some(cipher) = read_optional(&root.join(TEMPLATES_FILE), MAX_CONFIG).map_err(|_| BAD_SETTINGS.to_owned())? {
            return Self::decode(&cipher);
        }
        if has_recovery_book(root).map_err(|_| BAD_SETTINGS.to_owned())? {
            // A filesystem error may have moved a previous encrypted book aside. Do not start over.
            return Err(BAD_SETTINGS.into());
        }
        if let Some(raw) = read_optional(&root.join(LEGACY_FILE), MAX_LEGACY).map_err(|_| BAD_SETTINGS.to_owned())? {
            let legacy: LegacySettings = serde_json::from_slice(&raw).map_err(|_| BAD_SETTINGS.to_owned())?;
            let cipher = STANDARD.decode(legacy.credential_data).map_err(|_| BAD_SETTINGS.to_owned())?;
            let clear = Zeroizing::new(dpapi(&cipher, false).map_err(|_| BAD_SETTINGS.to_owned())?);
            let mut credentials = Zeroizing::new(serde_json::from_slice::<[String; 2]>(&clear).map_err(|_| BAD_SETTINGS.to_owned())?);
            let profile = Profile {
                upload: legacy.upload, download: legacy.download, bucket: legacy.bucket, prefix: legacy.prefix.unwrap_or_default(), expiry: None,
                access: std::mem::take(&mut credentials[0]), secret: std::mem::take(&mut credentials[1]),
            }.normalized().map_err(|_| BAD_SETTINGS.to_owned())?;
            // Do not rewrite either old file on launch, including legacy single-template configuration.
            return Ok(Self {
                selected_template: Some("默认".into()), templates: vec![Template { template_id: new_template_id(), name: "默认".into(), profile }],
                ..Self::default()
            });
        }
        Ok(Self::default())
    }

    fn decode(cipher: &[u8]) -> Result<Self, String> {
        let clear = Zeroizing::new(dpapi(cipher, false).map_err(|_| BAD_SETTINGS.to_owned())?);
        let raw: DiskBook = serde_json::from_slice(&clear).map_err(|_| BAD_SETTINGS.to_owned())?;
        if raw.version != 1 || raw.templates.len() > MAX_TEMPLATES {
            return Err(BAD_SETTINGS.into());
        }
        let close_behavior = match raw.close_behavior {
            0 => CloseBehavior::Ask, 1 => CloseBehavior::Exit, 2 => CloseBehavior::Background, _ => return Err(BAD_SETTINGS.into()),
        };
        let theme = match raw.theme { 1 => Theme::Light, 2 => Theme::Dark, _ => Theme::System };
        let mut settings = Self { selected_template: raw.selected_template, close_behavior, theme, always_on_top: raw.always_on_top, ..Self::default() };
        let mut ids = std::collections::HashMap::new();
        for row in &raw.templates {
            if let Some(id) = row.template_id.as_deref().filter(|id| valid_template_id(id)) {
                *ids.entry(id.to_owned()).or_insert(0usize) += 1;
            }
        }
        // A previously unset, missing, malformed or ambiguous target must not pick any bucket.
        settings.explorer_default_template_id = raw.explorer_default_template_id.filter(|id| ids.get(id)==Some(&1));
        for row in raw.templates {
            checked_name(&row.name).map_err(|_| BAD_SETTINGS.to_owned())?;
            if settings.template(&row.name).is_some() { return Err(BAD_SETTINGS.into()); }
            let id = row.template_id.filter(|id| ids.get(id)==Some(&1)).unwrap_or_else(new_template_id);
            settings.templates.push(Template { template_id:id, name:row.name, profile:row.profile.take_profile().map_err(|_| BAD_SETTINGS.to_owned())? });
        }
        // Older versions stored the Explorer role independently of display order.
        // Normalize the view in memory; only a later explicit save rewrites the book.
        settings.keep_default_first();
        Ok(settings)
    }

    pub fn save(&self) -> Result<(), String> {
        self.save_at(&data_root()?).map_err(|_| WRITE_SETTINGS.to_owned())
    }

    fn save_at(&self, root: &Path) -> Result<(), String> {
        private_directory(root).map_err(|_| WRITE_SETTINGS.to_owned())?;
        let data = DiskBook {
            version: 1, selected_template: self.selected_template.clone(),
            explorer_default_template_id: self.explorer_profile().map(|t|t.template_id.clone()),
            close_behavior: match self.close_behavior { CloseBehavior::Ask => 0, CloseBehavior::Exit => 1, CloseBehavior::Background => 2 },
            theme: match self.theme { Theme::System => 0, Theme::Light => 1, Theme::Dark => 2 },
            always_on_top: self.always_on_top,
            templates: self.templates.iter().map(|t| DiskTemplate { template_id: Some(t.template_id.clone()), name: t.name.clone(), profile: (&t.profile).into() }).collect(),
        };
        let clear = Zeroizing::new(serde_json::to_vec(&data).map_err(|_| WRITE_SETTINGS.to_owned())?);
        let cipher = dpapi(&clear, true).map_err(|_| WRITE_SETTINGS.to_owned())?;
        if cipher.len() > MAX_CONFIG { return Err("上传模板太大，无法保存。".into()); }
        if let Some(prior) = read_optional(&root.join(TEMPLATES_FILE), MAX_CONFIG).map_err(|_| WRITE_SETTINGS.to_owned())? {
            // Fail closed if the on-disk book turned corrupt after initial load.
            Self::decode(&prior)?;
        } else if has_recovery_book(root).map_err(|_| WRITE_SETTINGS.to_owned())? {
            return Err(WRITE_SETTINGS.into());
        }
        replace_file(root, TEMPLATES_FILE, &cipher).map_err(|_| WRITE_SETTINGS.to_owned())
    }

    pub fn active_profile(&self) -> Option<&Profile> {
        self.selected_template.as_deref().and_then(|n| self.template(n)).map(|t| &t.profile)
    }

    pub fn profile_by_name(&self, name: &str) -> Option<&Profile> {
        self.template(name).map(|t| &t.profile)
    }

    pub fn template(&self, name: &str) -> Option<&Template> {
        self.templates.iter().find(|t| ordinal_equal(OsStr::new(&t.name), OsStr::new(name)))
    }

    pub fn save_template(&mut self, name: &str, profile: Profile) -> Result<(), String> {
        let mut updated = self.clone();
        updated.apply_template(name, profile)?;
        updated.save()?;
        *self = updated;
        Ok(())
    }

    fn apply_template(&mut self, name: &str, profile: Profile) -> Result<(), String> {
        let name = checked_name(name)?;
        let profile = profile.normalized()?;
        if let Some(existing) = self.templates.iter_mut().find(|t| ordinal_equal(OsStr::new(&t.name), OsStr::new(name))) {
            existing.profile = profile;
            self.selected_template = Some(existing.name.clone());
        } else {
            if self.templates.len() >= MAX_TEMPLATES { return Err("最多保存 50 个模板。".into()); }
            self.templates.push(Template { template_id:new_template_id(), name: name.to_owned(), profile });
            self.selected_template = Some(name.to_owned());
        }
        Ok(())
    }

    pub fn save_template_input(&mut self, input: TemplateInput) -> Result<(), String> {
        let mut updated = self.clone();
        updated.apply_template_input(input)?;
        updated.save()?;
        *self = updated;
        Ok(())
    }

    fn apply_template_input(&mut self, input:TemplateInput) -> Result<(),String> {
        let id = input.template_id.clone();
        let active_id = self.selected_template.as_deref().and_then(|selected| self.template(selected))
            .map(|t| t.template_id.clone());
        let (name, profile) = self.template_input(input)?;
        if let Some(id) = id {
            let row = self.templates.iter_mut().find(|t| t.template_id == id).ok_or("找不到这个上传模板。")?;
            row.name = name.clone();
            row.profile = profile;
            if active_id.as_deref() == Some(id.as_str()) {
                self.selected_template = Some(name);
            }
            Ok(())
        } else {
            let active_name = self.selected_template.clone().filter(|_| active_id.is_some());
            self.apply_template(&name,profile)?;
            // First-run creation can make a target available, but editing the
            // list is not an instruction to redirect an existing selection.
            if active_name.is_some() {
                self.selected_template = active_name;
            }
            Ok(())
        }
    }

    fn template_input(&self, input: TemplateInput) -> Result<(String, Profile), String> {
        let name = checked_name(&input.name)?;
        let existing = if let Some(id) = input.template_id.as_deref() {
            let row = self.templates.iter().find(|t| t.template_id == id).ok_or("找不到这个上传模板。")?;
            if self.template(name).is_some_and(|other| other.template_id != row.template_id) {
                return Err("已存在同名上传模板。".into());
            }
            Some(row)
        } else {
            self.template(name)
        };
        let replacement = |new: Option<String>, old: Option<&String>| {
            new.filter(|v| !v.is_empty()).or_else(|| old.cloned()).unwrap_or_default()
        };
        let profile = Profile {
            upload: input.upload, download: input.download, bucket: input.bucket, prefix: input.prefix,
            access: replacement(input.access, existing.map(|t| &t.profile.access)),
            secret: replacement(input.secret, existing.map(|t| &t.profile.secret)),
            // Omitted: keep a previous custom value. Explicit blank: reset to mc default.
            expiry: input.expiry.or_else(|| existing.and_then(|t|t.profile.expiry.clone())),
        }.normalized()?;
        Ok((name.to_owned(),profile))
    }

    pub fn explorer_profile(&self) -> Option<&Template> {
        let id = self.explorer_default_template_id.as_deref().filter(|id| valid_template_id(id))?;
        let mut matching = self.templates.iter().filter(|t| t.template_id == id);
        let found = matching.next()?;
        matching.next().is_none().then_some(found)
    }

    fn apply_explorer_default(&mut self, value: Option<&str>) -> Result<(), String> {
        if let Some(id) = value {
            if !valid_template_id(id) || self.templates.iter().filter(|t| t.template_id == id).count()!=1 {
                return Err("找不到这个上传模板。".into());
            }
        }
        self.explorer_default_template_id = value.map(str::to_owned);
        self.keep_default_first();
        Ok(())
    }

    fn keep_default_first(&mut self) {
        let index = self.explorer_profile()
            .and_then(|default| self.templates.iter().position(|t| t.template_id == default.template_id));
        if let Some(index) = index {
            self.templates[..=index].rotate_right(1);
        }
    }

    pub fn set_explorer_default(&mut self, value: Option<&str>) -> Result<(), String> {
        let mut updated = self.clone();
        updated.apply_explorer_default(value)?;
        updated.save()?;
        *self = updated;
        Ok(())
    }

    /// Change the stable list order and, only on explicit confirmation, its
    /// Explorer default. The drag-and-drop selection is a separate preference.
    pub fn reorder_templates(&mut self, ordered_ids: Vec<String>, confirm_default: bool) -> Result<(), String> {
        self.reorder_templates_at(&ordered_ids, confirm_default, &data_root()?)
    }

    fn reorder_templates_at(&mut self, ordered_ids: &[String], confirm_default: bool, root: &Path) -> Result<(), String> {
        let mut updated = self.clone();
        if updated.apply_template_order(ordered_ids, confirm_default)? {
            updated.save_at(root)?;
            *self = updated;
        }
        Ok(())
    }

    fn apply_template_order(&mut self, ordered_ids: &[String], confirm_default: bool) -> Result<bool, String> {
        let stale = || "上传模板列表已变化，请刷新后再试。".to_owned();
        if ordered_ids.len() != self.templates.len() {
            return Err(stale());
        }
        let mut known = std::collections::HashMap::with_capacity(self.templates.len());
        for (position, template) in self.templates.iter().enumerate() {
            if !valid_template_id(&template.template_id) || known.insert(template.template_id.as_str(), position).is_some() {
                return Err(stale());
            }
        }
        let order = ordered_ids.iter().map(|id| known.remove(id.as_str()).ok_or_else(stale))
            .collect::<Result<Vec<_>, _>>()?;
        drop(known);
        let next_first = ordered_ids.first().map(String::as_str);
        let current_default = self.explorer_profile().map(|t| t.template_id.as_str());
        if !confirm_default && current_default.is_some_and(|id| Some(id) != next_first)
        {
            return Err("改变第一项会改变资源管理器右键上传的默认模板，请先确认。".into());
        }
        if confirm_default && next_first.is_none() {
            return Err("没有可设为默认的上传模板。".into());
        }
        let order_changed = order.iter().copied().ne(0..order.len());
        let default_changed = confirm_default && next_first != current_default;
        if !order_changed && !default_changed {
            return Ok(false);
        }
        // Do not modify the current book until every ID was validated.
        let mut previous = std::mem::take(&mut self.templates).into_iter().map(Some).collect::<Vec<_>>();
        self.templates = order.into_iter().map(|index| previous[index].take().expect("validated permutation")).collect();
        if confirm_default {
            self.explorer_default_template_id = ordered_ids.first().cloned();
        }
        Ok(true)
    }

    /// Delete a saved template without redirecting foreground uploads. If this
    /// was the Explorer default, only a confirmed deletion can promote the next.
    pub fn delete_template(&mut self, id: &str, confirm_default: bool) -> Result<(), String> {
        self.delete_template_at(id, confirm_default, &data_root()?)
    }

    fn delete_template_at(&mut self, id: &str, confirm_default: bool, root: &Path) -> Result<(), String> {
        let mut updated = self.clone();
        updated.apply_template_deletion(id, confirm_default)?;
        updated.save_at(root)?;
        *self = updated;
        Ok(())
    }

    fn apply_template_deletion(&mut self, id: &str, confirm_default: bool) -> Result<(), String> {
        let stale = || "找不到这个上传模板，请刷新后再试。".to_owned();
        if !valid_template_id(id) {
            return Err(stale());
        }
        let mut positions = self.templates.iter().enumerate().filter_map(|(index, t)| (t.template_id == id).then_some(index));
        let index = positions.next().ok_or_else(stale)?;
        if positions.next().is_some() {
            return Err(stale());
        }
        let deleting_default = self.explorer_profile().is_some_and(|t| t.template_id == id);
        if deleting_default && !confirm_default {
            return Err("删除当前默认模板会改变资源管理器右键上传的目标，请先确认。".into());
        }
        let deleting_selected = self.selected_template.as_deref().and_then(|name| self.template(name))
            .is_some_and(|t| t.template_id == id);
        self.templates.remove(index);
        if deleting_default {
            self.explorer_default_template_id = self.templates.first().map(|t| t.template_id.clone());
        }
        if deleting_selected {
            self.selected_template = None;
        }
        Ok(())
    }

    pub fn select_template(&mut self, name: &str) -> Result<(), String> {
        let name = self.template(name).map(|t| t.name.clone()).ok_or_else(|| "找不到这个上传模板。".to_owned())?;
        let mut updated = self.clone();
        updated.selected_template = Some(name);
        updated.save()?;
        *self = updated;
        Ok(())
    }

    pub fn set_close_behavior(&mut self, value: CloseBehavior) -> Result<(), String> {
        let mut updated = self.clone();
        updated.close_behavior = value;
        updated.save()?;
        *self = updated;
        Ok(())
    }

    pub fn set_theme(&mut self, value: Theme) -> Result<(), String> {
        let mut updated = self.clone();
        updated.theme = value;
        updated.save()?;
        *self = updated;
        Ok(())
    }

    pub fn set_always_on_top(&mut self, always_on_top: bool) -> Result<(), String> {
        self.set_always_on_top_at(always_on_top, &data_root()?)
    }

    fn set_always_on_top_at(&mut self, always_on_top: bool, root: &Path) -> Result<(), String> {
        let prior = std::mem::replace(&mut self.always_on_top, always_on_top);
        if let Err(error) = self.save_at(root) {
            self.always_on_top = prior;
            return Err(error);
        }
        Ok(())
    }

    pub fn view(&self) -> SettingsView {
        SettingsView {
            selected_template: self.selected_template.clone(), close_behavior: self.close_behavior, theme: self.theme,
            explorer_default_template_id: self.explorer_profile().map(|t| t.template_id.clone()),
            always_on_top: self.always_on_top,
            templates: self.templates.iter().map(|t| TemplateView {
                template_id: t.template_id.clone(), name: t.name.clone(), upload: t.profile.upload.clone(), download: t.profile.download.clone(),
                credentials_saved: !t.profile.access.is_empty() && !t.profile.secret.is_empty(),
                bucket: t.profile.bucket.clone(), prefix: t.profile.prefix.clone(), expiry: t.profile.expiry.clone(),
            }).collect(),
        }
    }
}

fn new_template_id() -> String { Uuid::new_v4().simple().to_string() }

fn valid_template_id(id: &str) -> bool {
    id.len()==32 && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn has_recovery_book(root: &Path) -> io::Result<bool> {
    let entries = match fs::read_dir(root) {
        Ok(e) => e,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    for entry in entries {
        let entry = entry?;
        let name = entry.file_name();
        if let Some(name) = name.to_str() {
            if let Some(uuid) = name.strip_prefix("templates.dat.").and_then(|s| s.strip_suffix(".backup")) {
                if uuid.len() == 32 && uuid.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return Ok(true);
                }
            }
        }
    }
    Ok(false)
}

fn checked_name(name: &str) -> Result<&str, String> {
    let stripped = name.trim();
    if stripped.is_empty() || stripped.encode_utf16().count() > 40 || stripped.chars().any(char::is_control) {
        return Err("模板名需要 1 到 40 个字符。".into());
    }
    Ok(stripped)
}

pub fn data_root() -> Result<PathBuf, String> {
    Ok(local_appdata()?.join("MinioDropLink"))
}

fn local_appdata() -> Result<PathBuf, String> {
    let path = env::var_os("LOCALAPPDATA").map(PathBuf::from).filter(|p| p.is_absolute());
    path.ok_or_else(|| "找不到当前 Windows 用户的本地应用目录。".to_owned())
}

fn wide(s: impl AsRef<OsStr>) -> Vec<u16> {
    s.as_ref().encode_wide().chain(std::iter::once(0)).collect()
}

fn ordinal_equal(left: &OsStr, right: &OsStr) -> bool {
    let l: Vec<u16> = left.encode_wide().collect();
    let r: Vec<u16> = right.encode_wide().collect();
    if l.is_empty() || r.is_empty() { return l == r; }
    let (Ok(ll), Ok(rl)) = (i32::try_from(l.len()), i32::try_from(r.len())) else { return false; };
    unsafe { CompareStringOrdinal(l.as_ptr(), ll, r.as_ptr(), rl, 1) == CSTR_EQUAL }
}

fn ensure_file(path: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_file() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0 => Ok(true),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Ok(_) => Err(io::Error::new(io::ErrorKind::InvalidData, "unsafe settings path")),
        Err(e) => Err(e),
    }
}

fn verify_optional_directory(path: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_dir() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0 => Ok(true),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Ok(_) => Err(io::Error::new(io::ErrorKind::InvalidData, "unsafe directory path")),
        Err(e) => Err(e),
    }
}

pub(crate) fn read_optional(path: &Path, limit: usize) -> io::Result<Option<Vec<u8>>> {
    let file = match OpenOptions::new().read(true).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(path) {
        Ok(f) => f, Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None), Err(e) => return Err(e),
    };
    let meta = file.metadata()?;
    if !meta.is_file() || meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 || meta.len() > limit as u64 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "unsafe settings file"));
    }
    let mut buf = Vec::new();
    file.take(limit as u64 + 1).read_to_end(&mut buf)?;
    if buf.len() > limit { return Err(io::Error::new(io::ErrorKind::InvalidData, "oversize settings file")); }
    Ok(Some(buf))
}

struct LocalBytes(*mut core::ffi::c_void);
impl Drop for LocalBytes {
    fn drop(&mut self) { if !self.0.is_null() { unsafe { LocalFree(self.0); } } }
}

fn current_sid() -> io::Result<String> {
    unsafe {
        let mut raw: HANDLE = null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut raw) == 0 { return Err(io::Error::last_os_error()); }
        let token = Handle(raw);
        let mut n = 0;
        GetTokenInformation(token.0, TokenUser, null_mut(), 0, &mut n);
        if (n as usize) < size_of::<TOKEN_USER>() { return Err(io::Error::last_os_error()); }
        let mut bytes = vec![0usize; (n as usize).div_ceil(size_of::<usize>())];
        if GetTokenInformation(token.0, TokenUser, bytes.as_mut_ptr().cast(), n, &mut n) == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut sid = null_mut();
        if ConvertSidToStringSidW((*bytes.as_ptr().cast::<TOKEN_USER>()).User.Sid, &mut sid) == 0 {
            return Err(io::Error::last_os_error());
        }
        let _free = LocalBytes(sid.cast());
        let mut n = 0;
        while *sid.add(n) != 0 { n += 1; }
        String::from_utf16(std::slice::from_raw_parts(sid, n)).map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid SID"))
    }
}

pub(crate) fn private_directory(path: &Path) -> io::Result<()> {
    if verify_optional_directory(path)? { return Ok(()); }
    let sid = current_sid()?;
    let sddl = wide(format!("D:P(A;OICI;FA;;;{sid})"));
    let mut desc = null_mut();
    unsafe {
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut desc, null_mut()) == 0 {
            return Err(io::Error::last_os_error());
        }
        let _free = LocalBytes(desc);
        let sa = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: desc, bInheritHandle: 0 };
        if CreateDirectoryW(wide(path).as_ptr(), &sa) != 0 { return Ok(()); }
        let err = io::Error::last_os_error();
        if err.raw_os_error() == Some(ERROR_ALREADY_EXISTS as i32) && verify_optional_directory(path)? { return Ok(()); }
        Err(err)
    }
}

pub(crate) fn dpapi(input: &[u8], protect: bool) -> io::Result<Vec<u8>> {
    let len = u32::try_from(input.len()).map_err(|_| io::ErrorKind::InvalidData)?;
    let source = CRYPT_INTEGER_BLOB { cbData: len, pbData: input.as_ptr() as *mut u8 };
    let mut target: CRYPT_INTEGER_BLOB = unsafe { zeroed() };
    unsafe {
        let ok = if protect {
            CryptProtectData(&source, null(), null(), null_mut(), null(), CRYPTPROTECT_UI_FORBIDDEN, &mut target)
        } else {
            CryptUnprotectData(&source, null_mut(), null(), null_mut(), null(), CRYPTPROTECT_UI_FORBIDDEN, &mut target)
        };
        if ok == 0 { return Err(io::Error::last_os_error()); }
        let _free = LocalBytes(target.pbData.cast());
        if target.cbData == 0 { return Ok(Vec::new()); }
        if target.pbData.is_null() { return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid protected data")); }
        let out = std::slice::from_raw_parts_mut(target.pbData, target.cbData as usize);
        let copy = out.to_vec();
        if !protect { out.zeroize(); }
        Ok(copy)
    }
}

struct TempPath(PathBuf);
impl Drop for TempPath { fn drop(&mut self) { let _ = fs::remove_file(&self.0); } }

pub(crate) fn replace_file(root: &Path, name: &str, data: &[u8]) -> io::Result<()> {
    let final_path = root.join(name);
    let temp = TempPath(root.join(format!("{name}.{}.tmp", Uuid::new_v4().simple())));
    {
        let mut file = OpenOptions::new().write(true).create_new(true).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(&temp.0)?;
        file.write_all(data)?;
        file.sync_all()?;
    }
    let final_w = wide(&final_path);
    let temp_w = wide(&temp.0);
    if ensure_file(&final_path)? {
        // ReplaceFileW moves the original to backup before replacement. Keep that encrypted backup only on failure.
        let backup = root.join(format!("{name}.{}.backup", Uuid::new_v4().simple()));
        let backup_w = wide(&backup);
        if unsafe { ReplaceFileW(final_w.as_ptr(), temp_w.as_ptr(), backup_w.as_ptr(), 0, null_mut(), null_mut()) } == 0 {
            let error = io::Error::last_os_error();
            // Some Win32 replacement errors move the original to the backup name before returning.
            // Restore only into an absent target. Never overwrite an unexpected target or delete a recovery copy.
            if !final_path.exists() && backup.is_file() {
                unsafe { MoveFileExW(backup_w.as_ptr(), final_w.as_ptr(), MOVEFILE_WRITE_THROUGH); }
            }
            return Err(error);
        }
        let _ = fs::remove_file(backup);
    } else if unsafe { MoveFileExW(temp_w.as_ptr(), final_w.as_ptr(), MOVEFILE_WRITE_THROUGH) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn registry_value(key: &str, name: &str) -> io::Result<Option<OsString>> {
    let key = wide(key);
    let name = wide(name);
    let flags = RRF_RT_REG_SZ | RRF_NOEXPAND;
    let mut cb = 0u32;
    let get = |typ: *mut u32, data: *mut core::ffi::c_void, size: *mut u32| unsafe {
        RegGetValueW(HKEY_CURRENT_USER, key.as_ptr(), name.as_ptr(), flags, typ, data, size)
    };
    let code = get(null_mut(), null_mut(), &mut cb);
    if matches!(code, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND) { return Ok(None); }
    if code != ERROR_SUCCESS { return Err(io::Error::from_raw_os_error(code as i32)); }
    if cb == 0 || cb > 64 * 1024 || cb % 2 != 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid registry string"));
    }
    let mut value = vec![0u16; cb as usize / 2 + 1];
    let code = get(null_mut(), value.as_mut_ptr().cast(), &mut cb);
    if code != ERROR_SUCCESS { return Err(io::Error::from_raw_os_error(code as i32)); }
    value.truncate(cb as usize / 2);
    while value.last() == Some(&0) { value.pop(); }
    if value.contains(&0) {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid registry string"));
    }
    Ok(Some(OsString::from_wide(&value)))
}

// Check the original spelling before Path normalizes separators or dot segments.
// Allow an optional final backslash for Inno's InstallLocation registry value.
fn plain_install_path(path: &Path, directory: bool) -> Option<PathBuf> {
    const SLASH: u16 = b'\\' as u16;
    let mut units = path.as_os_str().encode_wide().collect::<Vec<_>>();
    if units.len() < 3
        || !matches!(units[0], 0x41..=0x5a | 0x61..=0x7a)
        || units[1] != b':' as u16 || units[2] != SLASH
    {
        return None; // No UNC, device paths, or drive-relative paths.
    }
    if directory && units.len() > 3 && units.last() == Some(&SLASH) {
        units.pop();
    }
    if units.len() == 3 || units[3..].split(|&u| u == SLASH).any(|part| {
        part.is_empty() || matches!(part.last().copied(), Some(0x20 | 0x2e))
            || part.iter().any(|&u| u < 0x20 || matches!(u, 0x22 | 0x2a | 0x2f | 0x3a | 0x3c | 0x3e | 0x3f | 0x7c))
    }) {
        return None; // No ambiguous path fragments, alternate streams or quotes.
    }
    Some(PathBuf::from(OsString::from_wide(&units)))
}

fn recognize_install(executable: &Path, registered: &OsStr, install_location: &OsStr) -> Option<PathBuf> {
    let executable = plain_install_path(executable, false)?;
    let registered = plain_install_path(Path::new(registered), false)?;
    let install_dir = plain_install_path(Path::new(install_location), true)?;
    let expected = install_dir.join(INSTALL_EXE);
    if !ordinal_equal(executable.as_os_str(), expected.as_os_str())
        || !ordinal_equal(registered.as_os_str(), expected.as_os_str())
    {
        return None;
    }

    // GetDriveTypeW checks the drive itself, so a mapped network drive cannot
    // bypass the UNC spelling guard. DRIVE_FIXED = 3 in the Windows SDK.
    let parents = install_dir.ancestors().collect::<Vec<_>>();
    const DRIVE_FIXED: u32 = 3;
    if unsafe { GetDriveTypeW(wide(*parents.last()?).as_ptr()) } != DRIVE_FIXED {
        return None;
    }
    // Walk root-to-leaf with no traversal through a reparse-point directory.
    for parent in parents.into_iter().rev() {
        if !verify_optional_directory(parent).ok()? {
            return None;
        }
    }
    ensure_file(&expected).ok()?.then_some(expected)
}

fn installed_path() -> Option<PathBuf> {
    let executable = env::current_exe().ok()?;
    let registered = registry_value(INSTALL_KEY, "InstalledExe").ok()??;
    let location = registry_value(INNO_INSTALL_KEY, "InstallLocation").ok()??;
    recognize_install(&executable, &registered, &location)
}

fn startup_command(executable: &Path) -> OsString {
    let mut cmd = OsString::from("\"");
    cmd.push(executable);
    cmd.push("\" --startup");
    cmd
}

pub fn is_installed() -> bool { installed_path().is_some() }

pub fn startup_enabled() -> bool {
    installed_path().is_some_and(|p| {
        registry_value(RUN_KEY, RUN_NAME).ok().flatten().is_some_and(|v| ordinal_equal(&v, &startup_command(&p)))
    })
}

struct Key(HKEY);
impl Drop for Key { fn drop(&mut self) { unsafe { RegCloseKey(self.0); } } }

pub fn set_startup(enabled: bool) -> Result<(), String> {
    let p = installed_path().ok_or_else(|| BAD_INSTALL_PATH.to_owned())?;
    let command = startup_command(&p);
    let prior = registry_value(RUN_KEY, RUN_NAME).map_err(|_| "无法读取当前启动设置。".to_owned())?;
    let owned = prior.as_ref().is_some_and(|v| ordinal_equal(v, &command));
    if enabled && prior.is_some() && !owned { return Err("已有另一条同名启动入口，未覆盖。".into()); }
    if owned == enabled { return Ok(()); }
    let mut key: HKEY = null_mut();
    let key_w = wide(RUN_KEY);
    let name = wide(RUN_NAME);
    unsafe {
        let opened = if enabled {
            RegCreateKeyExW(HKEY_CURRENT_USER, key_w.as_ptr(), 0, null(), 0, KEY_SET_VALUE, null(), &mut key, null_mut())
        } else {
            RegOpenKeyExW(HKEY_CURRENT_USER, key_w.as_ptr(), 0, KEY_SET_VALUE, &mut key)
        };
        if !enabled && matches!(opened, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND) { return Ok(()); }
        if opened != ERROR_SUCCESS { return Err("无法写入当前启动设置。".into()); }
        let key = Key(key);
        let status = if enabled {
            let cmd = wide(command);
            RegSetValueExW(key.0, name.as_ptr(), 0, REG_SZ, cmd.as_ptr().cast(), (cmd.len() * 2) as u32)
        } else {
            RegDeleteValueW(key.0, name.as_ptr())
        };
        if status != ERROR_SUCCESS && !(status == ERROR_FILE_NOT_FOUND && !enabled) {
            return Err("无法写入当前启动设置。".into());
        }
    }
    Ok(())
}

struct Handle(HANDLE);
impl Drop for Handle {
    fn drop(&mut self) { if !self.0.is_null() { unsafe { CloseHandle(self.0); } } }
}

/// Keep alive on the main thread for the lifetime of the application, not in managed state.
pub struct InstanceGuard {
    single: Handle,
    _install: Handle,
}
impl Drop for InstanceGuard { fn drop(&mut self) { unsafe { ReleaseMutex(self.single.0); } } }

pub fn acquire_guard() -> Result<Option<InstanceGuard>, String> {
    let bad = || "无法建立 MinioDropLink 单实例保护。".to_owned();
    let sid = current_sid().map_err(|_| bad())?;
    let app = wide(format!(r"Local\MinioDropLink-{sid}"));
    let installer = wide(INSTALL_MUTEX);
    unsafe {
        let install = Handle(CreateMutexW(null(), 0, installer.as_ptr()));
        if install.0.is_null() { return Err(bad()); }
        let single = Handle(CreateMutexW(null(), 0, app.as_ptr()));
        if single.0.is_null() { return Err(bad()); }
        match WaitForSingleObject(single.0, 0) {
            WAIT_OBJECT_0 | WAIT_ABANDONED => Ok(Some(InstanceGuard { single, _install: install })),
            WAIT_TIMEOUT => Ok(None),
            _ => Err(bad()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn existing_fixture() -> Zeroizing<Vec<u8>> {
        // Synthetic v0.4.0 .NET serializer wire fixture: PascalCase fields, numeric enums, current-user DPAPI.
        Zeroizing::new(br#"{"Version":1,"SelectedTemplate":"UPGRADE","CloseBehavior":2,"Theme":2,"Templates":[{"Name":"upgrade","Profile":{"Upload":"http://127.0.0.1:9000","Download":"https://download.example.invalid","Access":"sample","Secret":"fixture-value","Bucket":"sample-bucket","Prefix":null}}]}"#.to_vec())
    }
    #[test]
    fn explicit_http_download_profile_survives_dpapi_without_changing_origin() {
        let mut wire:serde_json::Value=serde_json::from_slice(&existing_fixture()).unwrap();
        wire["Templates"][0]["Profile"]["Download"]=serde_json::json!("http://download.example.invalid:9080/");
        let clear=Zeroizing::new(serde_json::to_vec(&wire).unwrap());
        let sealed=dpapi(&clear,true).unwrap();
        let settings=Settings::decode(&sealed).unwrap();
        assert_eq!(settings.active_profile().unwrap().download,"http://download.example.invalid:9080");
        assert_eq!(settings.active_profile().unwrap().upload,"http://127.0.0.1:9000");
        assert_eq!(endpoint("https://download.example.invalid/",true).unwrap(),"https://download.example.invalid");
        for bad in ["ftp://download.example.invalid","http://someone@download.example.invalid",
            "http://download.example.invalid/sub/..","http://download.example.invalid/?q=1"] {
            assert!(endpoint(bad,true).is_err());
        }
    }
    #[test]
    fn current_user_dpapi_roundtrip_and_public_view_are_compatible() {
        let clear = existing_fixture();
        let sealed = dpapi(&clear, true).unwrap();
        assert_ne!(&sealed, &*clear);
        let settings = Settings::decode(&sealed).unwrap();
        assert_eq!(settings.close_behavior, CloseBehavior::Background);
        assert_eq!(settings.theme, Theme::Dark);
        assert_eq!(settings.active_profile().unwrap().secret, "fixture-value");
        assert_eq!(settings.active_profile().unwrap().expiry, None);
        let v = serde_json::to_value(settings.view()).unwrap();
        assert_eq!(v["selectedTemplate"], "UPGRADE");
        assert_eq!(v["templates"][0]["credentialsSaved"], true);
        assert!(v["templates"][0].get("access").is_none());
        assert!(v["templates"][0].get("secret").is_none());
        assert!(!v.to_string().contains("fixture-value"));
        // Exercise fail-closed parsing with an incomplete Windows-protected payload.
        assert!(Settings::decode(&sealed[..5]).is_err());
    }
    #[test]
    fn legacy_is_not_mutated_and_replace_roundtrips() {
        let root = env::temp_dir().join(format!("miniodroplink-settings-test-{}", Uuid::new_v4().simple()));
        private_directory(&root).unwrap();
        let clear = Zeroizing::new(br#"["sample","fixture-legacy"]"#.to_vec());
        let sealed = STANDARD.encode(dpapi(&clear, true).unwrap());
        let legacy = serde_json::json!({"Upload":"http://127.0.0.1:9000","Download":"https://download.example.invalid","Bucket":"sample-bucket","CredentialData":sealed}).to_string();
        fs::write(root.join(LEGACY_FILE), &legacy).unwrap();
        let mut settings = Settings::load_at(&root).unwrap();
        assert!(!root.join(TEMPLATES_FILE).exists());
        assert_eq!(settings.selected_template.as_deref(), Some("默认"));
        assert_eq!(settings.active_profile().unwrap().secret, "fixture-legacy");
        settings.theme = Theme::Dark;
        settings.save_at(&root).unwrap();
        settings.theme = Theme::Light;
        settings.save_at(&root).unwrap();
        assert_eq!(Settings::load_at(&root).unwrap().theme, Theme::Light);
        assert_eq!(fs::read_to_string(root.join(LEGACY_FILE)).unwrap(), legacy);
        fs::write(root.join(TEMPLATES_FILE), b"not dpapi").unwrap();
        assert!(settings.save_at(&root).is_err());
        assert_eq!(fs::read(root.join(TEMPLATES_FILE)).unwrap(), b"not dpapi");
        fs::rename(root.join(TEMPLATES_FILE), root.join("templates.dat.00000000000000000000000000000000.backup")).unwrap();
        assert!(Settings::load_at(&root).is_err());
        assert!(settings.save_at(&root).is_err());
        fs::remove_dir_all(&root).unwrap();
    }
    #[test]
    fn expiry_wire_preserves_edits_resets_explicit_blank_and_omits_default_on_disk() {
        let raw = existing_fixture();
        let encrypted=dpapi(&raw,true).unwrap();
        let mut settings=Settings::decode(&encrypted).unwrap();
        let base = serde_json::json!({"name":"upgrade","upload":"http://127.0.0.1:9000",
            "download":"https://download.example.invalid","bucket":"sample-bucket"});
        let mut custom=base.clone();
        custom["expiry"]=" 2D6H ".into();
        let (name, profile)=settings.template_input(serde_json::from_value(custom).unwrap()).unwrap();
        assert_eq!(profile.expiry.as_deref(),Some("2d6h"));
        settings.apply_template(&name,profile).unwrap();
        let current=settings.active_profile().unwrap();
        let disk=serde_json::to_value(DiskProfile::from(current)).unwrap();
        assert_eq!(disk["Expiry"],"2d6h");
        let read:DiskProfile=serde_json::from_value(disk).unwrap();
        assert_eq!(read.take_profile().unwrap().expiry.as_deref(),Some("2d6h"));
        let view=serde_json::to_value(settings.view()).unwrap();
        assert_eq!(view["templates"][0]["expiry"],"2d6h");
        let (_,still)=settings.template_input(serde_json::from_value(base.clone()).unwrap()).unwrap();
        assert_eq!(still.expiry.as_deref(),Some("2d6h"));
        let mut reset=base.clone();
        reset["expiry"]="".into();
        let (_,reset)=settings.template_input(serde_json::from_value(reset).unwrap()).unwrap();
        assert_eq!(reset.expiry,None);
        assert!(serde_json::to_value(DiskProfile::from(&reset)).unwrap().get("Expiry").is_none());
        let mut invalid=base;
        invalid["expiry"]="8d".into();
        assert!(settings.template_input(serde_json::from_value(invalid).unwrap()).is_err());
    }
    #[test]
    fn explorer_default_is_explicit_independent_and_survives_rename_and_reopen() {
        let root = env::temp_dir().join(format!("mdl-explorer-default-{}", Uuid::new_v4().simple()));
        let mut book=Settings::decode(&dpapi(&existing_fixture(),true).unwrap()).unwrap();
        assert!(book.explorer_profile().is_none());
        let mut other=book.active_profile().unwrap().clone();
        other.bucket="second-bucket".into();
        book.apply_template("selected",other).unwrap();
        let first=book.template("upgrade").unwrap().template_id.clone();
        let second=book.template("selected").unwrap().template_id.clone();
        assert_ne!(first,second);
        book.apply_explorer_default(Some(&first)).unwrap();
        assert_eq!(book.active_profile().unwrap().bucket,"second-bucket");
        assert_eq!(book.explorer_profile().unwrap().profile.bucket,"sample-bucket");
        book.save_at(&root).unwrap();
        let mut book=Settings::load_at(&root).unwrap();
        assert_eq!(book.view().explorer_default_template_id.as_deref(),Some(first.as_str()));
        assert_eq!(book.active_profile().unwrap().bucket,"second-bucket");
        let draft=|name:&str| serde_json::from_value(serde_json::json!({"templateId":first,"name":name,"upload":"http://127.0.0.1:9000",
            "download":"https://download.example.invalid","bucket":"sample-bucket"})).unwrap();
        assert!(book.apply_template_input(draft("SELECTED")).is_err());
        book.apply_template_input(draft("renamed")).unwrap();
        assert_eq!(book.explorer_profile().unwrap().name,"renamed");
        assert_eq!(book.explorer_profile().unwrap().profile.secret,"fixture-value");
        assert_eq!(book.selected_template.as_deref(),Some("selected"));
        book.apply_explorer_default(Some(&second)).unwrap();
        assert_eq!(book.active_profile().unwrap().bucket,"second-bucket");
        assert_eq!(book.explorer_profile().unwrap().profile.bucket,"second-bucket");
        book.templates.retain(|row|row.template_id!=second);
        assert!(book.explorer_profile().is_none());
        assert!(book.apply_explorer_default(Some(&second)).is_err());
        book.save_at(&root).unwrap();
        let mut book=Settings::load_at(&root).unwrap();
        assert!(book.explorer_profile().is_none());
        book.apply_explorer_default(Some(&first)).unwrap();
        book.apply_explorer_default(None).unwrap();
        assert!(book.explorer_profile().is_none());
        fs::remove_dir_all(&root).unwrap();
    }
    fn ids(book: &Settings) -> Vec<String> {
        book.templates.iter().map(|t| t.template_id.clone()).collect()
    }

    #[test]
    fn preexisting_explicit_default_moves_first_when_read_without_rewriting_book() {
        let root = env::temp_dir().join(format!("mdl-template-order-legacy-{}", Uuid::new_v4().simple()));
        private_directory(&root).unwrap();
        let mut wire: serde_json::Value = serde_json::from_slice(&existing_fixture()).unwrap();
        let first = new_template_id();
        let former_default = new_template_id();
        wire["Templates"][0]["TemplateId"] = first.clone().into();
        let mut second = wire["Templates"][0].clone();
        second["Name"] = "prior-default".into();
        second["TemplateId"] = former_default.clone().into();
        second["Profile"]["Bucket"] = "previous-bucket".into();
        wire["Templates"].as_array_mut().unwrap().push(second);
        wire["ExplorerDefaultTemplateId"] = former_default.clone().into();
        let ciphertext = dpapi(&serde_json::to_vec(&wire).unwrap(), true).unwrap();
        fs::write(root.join(TEMPLATES_FILE), &ciphertext).unwrap();
        let book = Settings::load_at(&root).unwrap();
        assert_eq!(ids(&book), vec![former_default, first]);
        assert_eq!(book.explorer_profile().unwrap().profile.bucket, "previous-bucket");
        assert_eq!(book.active_profile().unwrap().bucket, "sample-bucket");
        assert_eq!(fs::read(root.join(TEMPLATES_FILE)).unwrap(), ciphertext);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn template_order_and_default_change_are_validated_and_committed_together() {
        let root = env::temp_dir().join(format!("mdl-template-order-test-{}", Uuid::new_v4().simple()));
        let mut book = Settings::decode(&dpapi(&existing_fixture(), true).unwrap()).unwrap();
        let profile = book.active_profile().unwrap().clone();
        book.apply_template("second", profile.clone()).unwrap();
        book.apply_template("selected", profile.clone()).unwrap();
        let original = ids(&book);
        let [first, second, selected]: [String; 3] = original.clone().try_into().unwrap();
        let same_first = vec![first.clone(), selected.clone(), second.clone()];
        let changed_first = vec![second.clone(), first.clone(), selected.clone()];
        book.save_at(&root).unwrap();
        assert!(Settings::load_at(&root).unwrap().explorer_profile().is_none());
        // Rearranging the top row of a book with no default does not enable one.
        book.reorder_templates_at(&changed_first, false, &root).unwrap();
        let mut book = Settings::load_at(&root).unwrap();
        assert_eq!(ids(&book), changed_first);
        assert!(book.explorer_profile().is_none());
        book.reorder_templates_at(&same_first, false, &root).unwrap();
        let mut book = Settings::load_at(&root).unwrap();
        assert_eq!(ids(&book), same_first);
        assert!(book.explorer_profile().is_none());

        let ciphertext = fs::read(root.join(TEMPLATES_FILE)).unwrap();
        for invalid in [
            vec![first.clone(), first.clone(), second.clone()],
            vec![first.clone(), selected.clone(), new_template_id()],
            vec![first.clone(), selected.clone()],
        ] {
            assert!(book.reorder_templates_at(&invalid, true, &root).is_err());
        }
        assert_eq!(ids(&book), same_first);
        assert_eq!(fs::read(root.join(TEMPLATES_FILE)).unwrap(), ciphertext);
        let blocked = root.join("file-not-directory");
        fs::write(&blocked, b"blocked").unwrap();
        assert!(book.reorder_templates_at(&changed_first, true, &blocked).is_err());
        assert_eq!(ids(&book), same_first);
        assert!(book.explorer_profile().is_none());

        // Explicitly enabling the current first item is meaningful even if no rows move.
        book.reorder_templates_at(&same_first, true, &root).unwrap();
        assert_eq!(book.explorer_profile().unwrap().template_id, first);
        book.reorder_templates_at(&original, false, &root).unwrap();
        assert_eq!(book.explorer_profile().unwrap().template_id, first);
        assert!(book.reorder_templates_at(&changed_first, false, &root).is_err());
        assert_eq!(ids(&Settings::load_at(&root).unwrap()), original);
        assert_eq!(book.explorer_profile().unwrap().template_id, first);
        book.reorder_templates_at(&changed_first, true, &root).unwrap();
        let mut book = Settings::load_at(&root).unwrap();
        assert_eq!(ids(&book), changed_first);
        assert_eq!(book.explorer_profile().unwrap().template_id, second);
        assert_eq!(book.selected_template.as_deref(), Some("selected"));
        book.apply_template("fourth", profile.clone()).unwrap();
        book.apply_template("selected", profile).unwrap();
        assert_eq!(&ids(&book)[..3], &changed_first);
        assert_eq!(book.explorer_profile().unwrap().template_id, second);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn deleting_default_requires_consent_and_atomically_uses_next_or_none() {
        let root = env::temp_dir().join(format!("mdl-template-delete-{}", Uuid::new_v4().simple()));
        let mut book = Settings::decode(&dpapi(&existing_fixture(), true).unwrap()).unwrap();
        let profile = book.active_profile().unwrap().clone();
        book.apply_template("second", profile.clone()).unwrap();
        book.apply_template("selected", profile).unwrap();
        let original = ids(&book);
        let [first, second, selected]: [String; 3] = original.clone().try_into().unwrap();
        book.apply_explorer_default(Some(&first)).unwrap();
        book.save_at(&root).unwrap();
        let ciphertext = fs::read(root.join(TEMPLATES_FILE)).unwrap();

        assert!(book.delete_template_at(&first, false, &root).is_err());
        assert!(book.delete_template_at(&new_template_id(), true, &root).is_err());
        let blocked = root.join("file-not-directory");
        fs::write(&blocked, b"blocked").unwrap();
        assert!(book.delete_template_at(&first, true, &blocked).is_err());
        assert_eq!(ids(&book), original);
        assert_eq!(book.explorer_profile().unwrap().template_id, first);
        assert_eq!(fs::read(root.join(TEMPLATES_FILE)).unwrap(), ciphertext);

        book.delete_template_at(&first, true, &root).unwrap();
        let mut book = Settings::load_at(&root).unwrap();
        assert_eq!(ids(&book), vec![second.clone(), selected.clone()]);
        assert_eq!(book.explorer_profile().unwrap().template_id, second);
        assert_eq!(book.selected_template.as_deref(), Some("selected"));

        book.delete_template_at(&selected, false, &root).unwrap();
        let mut book = Settings::load_at(&root).unwrap();
        assert!(book.active_profile().is_none());
        assert_eq!(book.explorer_profile().unwrap().template_id, second);
        assert!(book.delete_template_at(&second, false, &root).is_err());
        book.delete_template_at(&second, true, &root).unwrap();
        let book = Settings::load_at(&root).unwrap();
        assert!(book.templates.is_empty());
        assert!(book.explorer_profile().is_none());
        assert!(book.active_profile().is_none());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn deleting_first_from_an_unconfigured_default_never_enables_explorer_upload() {
        let root = env::temp_dir().join(format!("mdl-template-delete-unset-{}", Uuid::new_v4().simple()));
        let mut book = Settings::decode(&dpapi(&existing_fixture(), true).unwrap()).unwrap();
        let profile = book.active_profile().unwrap().clone();
        book.apply_template("selected", profile).unwrap();
        let first = book.templates[0].template_id.clone();
        book.save_at(&root).unwrap();
        book.delete_template_at(&first, true, &root).unwrap();
        let book = Settings::load_at(&root).unwrap();
        assert_eq!(book.templates.len(), 1);
        assert_eq!(book.selected_template.as_deref(), Some("selected"));
        assert!(book.explorer_profile().is_none());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn template_manager_edits_do_not_redirect_a_foreground_selection() {
        let root = env::temp_dir().join(format!("mdl-template-selected-{}", Uuid::new_v4().simple()));
        let mut book = Settings::default();
        let draft = |id: Option<&str>, name: &str, bucket: &str| -> TemplateInput {
            serde_json::from_value(serde_json::json!({
                "templateId": id, "name": name, "bucket": bucket,
                "upload": "http://127.0.0.1:9000", "download": "https://download.example.invalid",
                "access": "sample", "secret": "test-only-value"
            })).unwrap()
        };
        book.apply_template_input(draft(None, "active", "active-bucket")).unwrap();
        assert_eq!(book.active_profile().unwrap().bucket, "active-bucket");
        book.apply_template_input(draft(None, "other", "other-bucket")).unwrap();
        let active_id = book.template("active").unwrap().template_id.clone();
        let other_id = book.template("other").unwrap().template_id.clone();
        let original = ids(&book);
        book.apply_template_input(draft(Some(&other_id), "renamed other", "changed-other")).unwrap();
        assert_eq!(book.selected_template.as_deref(), Some("active"));
        assert_eq!(book.active_profile().unwrap().bucket, "active-bucket");
        book.apply_template_input(draft(Some(&active_id), "renamed active", "new-active")).unwrap();
        book.save_at(&root).unwrap();
        let mut book = Settings::load_at(&root).unwrap();
        assert_eq!(book.selected_template.as_deref(), Some("renamed active"));
        assert_eq!(book.active_profile().unwrap().bucket, "new-active");
        assert_eq!(ids(&book), original);
        book.selected_template = None;
        book.apply_template_input(draft(Some(&other_id), "still other", "other-bucket")).unwrap();
        assert!(book.active_profile().is_none());
        book.apply_template_input(draft(None, "new target", "new-bucket")).unwrap();
        assert_eq!(book.selected_template.as_deref(), Some("new target"));
        assert!(book.explorer_profile().is_none());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn explorer_default_rejects_ambiguous_and_missing_wire_ids() {
        let mut json:serde_json::Value=serde_json::from_slice(&existing_fixture()).unwrap();
        let id=new_template_id();
        json["ExplorerDefaultTemplateId"]=id.clone().into();
        let read=|v:&serde_json::Value| Settings::decode(&dpapi(&serde_json::to_vec(v).unwrap(),true).unwrap()).unwrap();
        assert!(read(&json).explorer_profile().is_none());
        json["Templates"][0]["TemplateId"]=id.into();
        let mut duplicate=json["Templates"][0].clone();
        duplicate["Name"]="duplicate".into();
        json["Templates"].as_array_mut().unwrap().push(duplicate);
        let book=read(&json);
        assert!(book.explorer_profile().is_none());
        assert_ne!(book.templates[0].template_id,book.templates[1].template_id);
    }
    #[test]
    fn always_on_top_defaults_off_persists_and_rolls_back_on_save_failure() {
        let root = env::temp_dir().join(format!("miniodroplink-topmost-test-{}", Uuid::new_v4().simple()));
        let mut settings = Settings::decode(&dpapi(&existing_fixture(), true).unwrap()).unwrap();
        assert!(!Settings::default().always_on_top);
        assert!(!settings.always_on_top);
        settings.set_always_on_top_at(true, &root).unwrap();
        let reopened = Settings::load_at(&root).unwrap();
        assert!(reopened.always_on_top);
        let view = serde_json::to_value(reopened.view()).unwrap();
        assert_eq!(view["alwaysOnTop"], true);
        assert_eq!(view["selectedTemplate"], "UPGRADE");

        let blocked = root.join("not-a-directory");
        fs::write(&blocked, b"block settings writes").unwrap();
        assert!(settings.set_always_on_top_at(false, &blocked).is_err());
        assert!(settings.always_on_top);
        assert!(Settings::load_at(&root).unwrap().always_on_top);

        settings.set_always_on_top_at(false, &root).unwrap();
        assert!(!Settings::load_at(&root).unwrap().always_on_top);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn installed_path_requires_two_matching_markers_and_an_ordinary_local_file() {
        let root = env::temp_dir().join(format!("mdl-custom-install-{}", Uuid::new_v4().simple()));
        let install = root.join("工具 Apps");
        let portable = root.join("portable");
        fs::create_dir_all(&install).unwrap();
        fs::create_dir_all(&portable).unwrap();
        let actual = install.join(INSTALL_EXE);
        let portable_exe = portable.join(INSTALL_EXE);
        fs::write(&actual, b"synthetic file identity").unwrap();
        fs::write(&portable_exe, b"synthetic portable copy").unwrap();
        let mut trail = install.as_os_str().to_owned();
        trail.push(r"\");
        assert_eq!(recognize_install(&actual, actual.as_os_str(), &trail).as_deref(), Some(actual.as_path()));
        assert!(recognize_install(&portable_exe, actual.as_os_str(), &trail).is_none());
        assert!(recognize_install(&portable_exe, portable_exe.as_os_str(), &trail).is_none());
        assert!(recognize_install(&actual, portable_exe.as_os_str(), &trail).is_none());
        assert!(recognize_install(&actual, actual.as_os_str(), portable.as_os_str()).is_none());
        assert!(recognize_install(&actual, actual.as_os_str(), OsStr::new("")).is_none());
        fs::remove_file(&actual).unwrap();
        fs::create_dir(&actual).unwrap();
        assert!(recognize_install(&actual, actual.as_os_str(), &trail).is_none());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn install_path_does_not_normalize_untrusted_ambiguous_syntax() {
        for path in [
            r"\\server\share\MinioDropLink.exe", r"\\?\C:\MinioDropLink.exe", r"C:MinioDropLink.exe",
            r"C:\tools\..\MinioDropLink.exe", r"C:\tools\.\MinioDropLink.exe", r"C:\tools.\MinioDropLink.exe",
            r"C:\tools \MinioDropLink.exe", r"C:\tools\MinioDropLink.exe:stream", r"C:/tools/MinioDropLink.exe",
            r#"C:\tools\bad"name\MinioDropLink.exe"#, r"C:\tools\\MinioDropLink.exe",
        ] {
            assert!(plain_install_path(Path::new(path), false).is_none());
        }
        assert!(plain_install_path(Path::new(r"d:\工具 Apps\MinioDropLink.exe"), false).is_some());
        assert!(plain_install_path(Path::new(r"d:\工具 Apps\"), true).is_some());
    }

    #[test]
    fn startup_argument_reuses_v04_path_quoting() {
        assert_eq!(startup_command(Path::new(r"C:\Users\Space Name\AppData\Local\Programs\MinioDropLink\MinioDropLink.exe")),
            r#""C:\Users\Space Name\AppData\Local\Programs\MinioDropLink\MinioDropLink.exe" --startup"#);
    }
}
