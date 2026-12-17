use zed_extension_api::{self as zed, settings::LspSettings, Result};

struct Marmennill;

impl zed::Extension for Marmennill {
    fn new() -> Self {
        Self
    }

    fn language_server_command(
        &mut self,
        id: &zed::LanguageServerId,
        worktree: &zed::Worktree,
    ) -> Result<zed::Command> {
        let (path, args, env) = LspSettings::for_worktree(id.as_ref(), worktree)?
            .binary
            .map(|binary| (binary.path, binary.arguments, binary.env))
            .unwrap_or_default();
        let command = path
            .or_else(|| worktree.which("marmennill"))
            .ok_or("Install marmennill on PATH or set lsp.marmennill.binary.path")?;
        Ok(zed::Command {
            command,
            args: args.unwrap_or_else(|| vec!["--stdio".into()]),
            env: env.unwrap_or_default().into_iter().collect(),
        })
    }

    fn language_server_initialization_options(
        &mut self,
        id: &zed::LanguageServerId,
        worktree: &zed::Worktree,
    ) -> Result<Option<zed::serde_json::Value>> {
        Ok(LspSettings::for_worktree(id.as_ref(), worktree)?.initialization_options)
    }
}

zed::register_extension!(Marmennill);
