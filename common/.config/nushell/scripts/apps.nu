# apps.nu
# Automated application release installer and updater for GitHub releases and local archives.
# Supports shared catalog recipes and device-specific activation configs.

use misc.nu [has-binary nu-fail]

# -----------------------------------------------------------------------------------------
# Global Application Recipe Catalog
# -----------------------------------------------------------------------------------------

export const APP_CATALOG = {
    spotifast: {
        repo: "crmne/spotifast"
        asset: '^spotifast-.*-x86_64-unknown-linux-gnu\.tar\.gz$'
        strategy: "cargo_desktop"
        binary: "spotifast"
        description: "Native Spotify desktop client (GTK/Rust)"
    }
    zapfast: {
        repo: "crmne/zapfast"
        asset: '^zapfast-.*-x86_64-unknown-linux-gnu\.tar\.gz$'
        strategy: "cargo_desktop"
        binary: "zapfast"
        description: "Native WhatsApp desktop client (GTK/Rust)"
    }
    aerion: {
        repo: "hkdb/aerion"
        asset: '^aerion-linux-amd64\.tar\.gz$'
        strategy: "installer_script"
        script: "install.sh"
        description: "Aerion Email Client"
    }
}

# -----------------------------------------------------------------------------------------
# Device Configuration & State Loaders
# -----------------------------------------------------------------------------------------

# Returns the standard path for device-specific apps.toml
def get-config-path [] {
    let base = if ($env.XDG_CONFIG_HOME? | is-not-empty) {
        $env.XDG_CONFIG_HOME
    } else {
        $nu.home-dir | path join ".config"
    }
    $base | path join "nushell" "apps.toml"
}

# Returns the standard path for persistent release state (used for rolling/tagged releases)
def get-state-path [] {
    let base = if ($env.XDG_STATE_HOME? | is-not-empty) {
        $env.XDG_STATE_HOME
    } else {
        $nu.home-dir | path join ".local" "state"
    }
    $base | path join "nushell" "apps-state.json"
}

def load-app-state [] {
    let state_path = (get-state-path)
    if not ($state_path | path exists) {
        return {}
    }

    try { open $state_path } catch { {} }
}

def save-app-state [app_name: string, release: record, asset: record] {
    let state_path = (get-state-path)
    mkdir ($state_path | path dirname)
    let current = (load-app-state)
    let entry = {
        tag_name: $release.tag_name,
        asset_id: ($asset.id? | default null),
        asset_updated_at: ($asset.updated_at? | default null),
        asset_digest: ($asset.digest? | default null),
    }
    $current | upsert $app_name $entry | to json | save -f $state_path
}

# Loads device configuration from apps.toml (if present)
def load-device-config [] {
    let cfg_path = (get-config-path)
    if not ($cfg_path | path exists) {
        return { enabled: null, custom: {} }
    }

    try {
        let content = (open $cfg_path)
        {
            enabled: ($content.enabled? | default null),
            custom: ($content.custom? | default {})
        }
    } catch {
        print -e $"(ansi yellow)Warning: Could not parse ($cfg_path). Falling back to global catalog.(ansi reset)"
        { enabled: null, custom: {} }
    }
}

# Merges catalog recipes with device-specific custom recipes
def resolve-registry [] {
    let cfg = (load-device-config)
    $APP_CATALOG | merge ($cfg.custom? | default {})
}

# Returns list of application keys active on this specific machine
def get-active-apps [] {
    let cfg = (load-device-config)
    let registry = (resolve-registry)
    if ($cfg.enabled | is-not-empty) {
        let custom_keys = ($cfg.custom | columns)
        ($cfg.enabled | append $custom_keys | uniq | where { |a| $a in $registry })
    } else {
        $registry | columns
    }
}

# Autocompletion provider covering all resolved apps
def "nu-complete apps" [] {
    resolve-registry | columns
}

# Scaffolds a local apps.toml template if not already present, or resets it when force is true
def init-device-config [force: bool = false] {
    let cfg_path = (get-config-path)
    if ($cfg_path | path exists) and not $force {
        print $"(ansi yellow)Configuration already exists at: ($cfg_path)(ansi reset)"
        print $"(ansi dark_gray)Tip: Run 'update-app --init --force' to overwrite with the default template.(ansi reset)"
        return
    }

    mkdir ($cfg_path | path dirname)

    let template = '# =============================================================================
# Device-Specific Application Configuration
# =============================================================================
# Applications from the shared catalog to keep updated on this machine.
# Run `update-app --list` to view all available catalog recipes.

enabled = [
    "spotifast",
    "zapfast",
    "aerion",
]

# (Optional) Custom machine-specific applications not in the shared catalog.
# Omit `repo` and `asset` for local-only apps installed via `update-app <app> --from <path>`.
# Example:
# [custom.my-tool]
# repo = "owner/repo"
# tag = "twilight-1"            # optional, fetch a specific/rolling release tag directly
# rolling = true                # optional, compare remote asset metadata instead of tag version
# asset = ''^my-tool-.*-linux-x86_64\.tar\.gz$''
# strategy = "deb"              # "cargo_desktop" | "bundle_desktop" | "installer_script" | "binary" | "deb"
# binary = "my-tool"            # optional, binary name inside archive (defaults to app key)
# bin_name = "my-tool-custom"   # optional, symlink/desktop/icon name to avoid PATH collisions
# install_dir = "/opt/my-tool"  # optional, target folder for bundle_desktop (defaults to ~/.local/opt/<app>)
# package = "my-tool-bin"       # optional package name for deb strategy
# description = "Internal CLI tool"
'

    $template | save -f $cfg_path
    if $force {
        print $"(ansi green)✓ Overwrote device application config at ($cfg_path)(ansi reset)"
    } else {
        print $"(ansi green)✓ Created device application config at ($cfg_path)(ansi reset)"
    }
}

# -----------------------------------------------------------------------------------------
# GitHub Release & Archive Helpers
# -----------------------------------------------------------------------------------------

# Fetch latest, pre-release, or specific tag release metadata from GitHub API
def fetch-release [repo: string, pre_release: bool, tag?: string] {
    let headers = if ($env.GITHUB_TOKEN? | is-not-empty) {
        { Authorization: $"Bearer ($env.GITHUB_TOKEN)" }
    } else {
        {}
    }

    if ($tag | is-not-empty) {
        let encoded_tag = ($tag | url encode)
        let url = $"https://api.github.com/repos/($repo)/releases/tags/($encoded_tag)"
        return (try {
            http get --headers $headers $url
        } catch {
            nu-fail $"Failed to fetch release tag '($tag)' for '($repo)' from GitHub API." -c "GITHUB_API_ERROR"
            null
        })
    }

    let url = $"https://api.github.com/repos/($repo)/releases"
    let releases = try {
        http get --headers $headers $url
    } catch {
        nu-fail $"Failed to connect to GitHub API for '($repo)'. Check network or API rate limits." -c "GITHUB_API_ERROR"
        return null
    }

    if ($releases | is-empty) {
        nu-fail $"No releases found on GitHub for '($repo)'." -c "NO_RELEASES"
        return null
    }

    if $pre_release {
        $releases | first
    } else {
        let stable = ($releases | where prerelease == false)
        if ($stable | is-empty) { $releases | first } else { $stable | first }
    }
}

# Resolve target release asset using exact name or regex pattern
def find-asset [release: record, asset_pattern: string] {
    let assets = $release.assets
    if ($assets | is-empty) {
        return null
    }

    let exact = ($assets | where name == $asset_pattern | get -o 0)
    if ($exact | is-not-empty) {
        return $exact
    }

    $assets | where name =~ $asset_pattern | get -o 0
}

# Extract archive based on file extension
def unpack-archive [archive_path: path, dest_dir: path] {
    if ($archive_path | str ends-with ".tar.gz") or ($archive_path | str ends-with ".tgz") {
        tar -xzf $archive_path -C $dest_dir
    } else if ($archive_path | str ends-with ".tar.xz") {
        tar -xJf $archive_path -C $dest_dir
    } else if ($archive_path | str ends-with ".zip") {
        unzip -q $archive_path -d $dest_dir
    } else {
        tar -xf $archive_path -C $dest_dir
    }
}

# -----------------------------------------------------------------------------------------
# Version Probing & Normalization
# -----------------------------------------------------------------------------------------

# Normalizes version strings by removing common prefixes (v, V, app-v, etc.)
def normalize-version [ver: string] {
    if ($ver | is-empty) { return "" }
    $ver | str trim | str replace -r "^[a-zA-Z_-]*v?" ""
}

# Resolves the installation directory for bundled desktop applications
def get-bundle-dir [app_name: string, config: record] {
    if ($config.install_dir? | is-not-empty) {
        $config.install_dir | path expand
    } else {
        "~/.local/opt" | path expand | path join $app_name
    }
}

# Checks if the target path (or its nearest existing ancestor) is writable by the current user
def is-path-writable [target: path] {
    mut probe = $target
    while not ($probe | path exists) {
        let parent = ($probe | path dirname)
        if $parent == $probe {
            return false
        }
        $probe = $parent
    }
    (^test -w $probe | complete).exit_code == 0
}

# Checks whether the application binary/bundle is physically present on disk
def is-app-present [app_name: string, config: record, installed_ver?: string] {
    if ($installed_ver | is-not-empty) {
        return true
    }

    let binary = ($config.binary? | default $app_name)
    let bin_name = ($config.bin_name? | default $binary)
    let strategy = ($config.strategy? | default "binary")

    match $strategy {
        "bundle_desktop" | "flutter_desktop" => {
            let bundle_bin = (get-bundle-dir $app_name $config | path join $binary)
            let legacy_bin = ("~/.local/share" | path expand | path join $app_name $binary)
            ($bundle_bin | path exists) or ($legacy_bin | path exists)
        },
        "cargo_desktop" | "binary" => {
            ("~/.local/bin" | path expand | path join $bin_name) | path exists
        },
        _ => { false }
    }
}

# Probes the currently installed version on the local system
def get-installed-version [app_name: string, config: record] {
    let binary = ($config.binary? | default $app_name)
    let bin_name = ($config.bin_name? | default $binary)
    let strategy = ($config.strategy? | default "binary")

    # Custom version command override if specified in configuration
    if ($config.version_cmd? | is-not-empty) {
        let custom_out = try {
            match ($config.version_cmd | describe) {
                "string" => { ^$config.version_cmd | complete },
                _ => {
                    let cmd = ($config.version_cmd | first)
                    let args = ($config.version_cmd | skip 1)
                    ^$cmd ...$args | complete
                }
            }
        } catch { { exit_code: 1, stdout: "" } }

        if $custom_out.exit_code == 0 and ($custom_out.stdout | is-not-empty) {
            let parsed = ($custom_out.stdout | parse -r '(?P<ver>(?:\d+\.)+\d+(?:[a-zA-Z]+|-[a-zA-Z0-9.]+)*)' | get -o ver.0)
            return (if ($parsed | is-not-empty) { $parsed | str trim } else { $custom_out.stdout | str trim })
        }
    }

    # Strategy: Debian package query
    if ($strategy == "deb" or $strategy == "apt") {
        if not (has-binary dpkg-query) {
            return null
        }
        let pkg = ($config.package? | default ($config.binary? | default $app_name))
        return (try {
            let ver = (^dpkg-query -W -f='${Version}' $pkg | complete)
            if $ver.exit_code == 0 and ($ver.stdout | is-not-empty) {
                $ver.stdout | str trim
            } else {
                null
            }
        } catch { null })
    }

    # Strategy: Desktop application bundle (e.g. Flutter/Electron version.json)
    let bundle_ver_file = (get-bundle-dir $app_name $config | path join "data" "flutter_assets" "version.json")
    let legacy_ver_file = ("~/.local/share" | path expand | path join $app_name "data" "flutter_assets" "version.json")
    let flutter_ver_file = if ($bundle_ver_file | path exists) { $bundle_ver_file } else { $legacy_ver_file }
    if ($flutter_ver_file | path exists) {
        let v = (try { (open $flutter_ver_file).version? } catch { null })
        if ($v | is-not-empty) {
            return ($v | str trim)
        }
    }

    # For bundle_desktop, probe the bundle's own binary directly to avoid PATH collisions (e.g. /usr/bin/zen)
    let probe_cmd = if ($strategy in ["bundle_desktop", "flutter_desktop"]) {
        let bundle_bin = (get-bundle-dir $app_name $config | path join $binary)
        let legacy_bin = ("~/.local/share" | path expand | path join $app_name $binary)
        if ($bundle_bin | path exists) {
            $bundle_bin
        } else if ($legacy_bin | path exists) {
            $legacy_bin
        } else {
            return null
        }
    } else {
        if not (has-binary $bin_name) {
            return null
        }
        $bin_name
    }

    try {
        let res = (try { ^$probe_cmd --version | complete } catch { { exit_code: 1, stdout: "" } })
        let out = if $res.exit_code == 0 and ($res.stdout | is-not-empty) {
            $res.stdout
        } else {
            let res_short = (try { ^$probe_cmd -V | complete } catch { { exit_code: 1, stdout: "" } })
            if $res_short.exit_code == 0 { $res_short.stdout } else { "" }
        }

        if ($out | is-empty) {
            return null
        }

        let parsed = ($out | parse -r '(?P<ver>(?:\d+\.)+\d+(?:[a-zA-Z]+|-[a-zA-Z0-9.]+)*)' | get -o ver.0)
        if ($parsed | is-not-empty) {
            $parsed | str trim
        } else {
            null
        }
    } catch {
        null
    }
}

# -----------------------------------------------------------------------------------------
# Installation Strategies
# -----------------------------------------------------------------------------------------

# Strategy: Cargo/Rust desktop application bundle
def install-cargo-desktop [app_name: string, config: record, temp_dir: path] {
    let binary = ($config.binary? | default $app_name)

    let subdirs = (ls $temp_dir | where type == "dir" | get name)
    let base_dir = if (($temp_dir | path join $binary) | path exists) and ((($temp_dir | path join $binary) | path type) == "file") {
        $temp_dir
    } else if ($subdirs | length) == 1 {
        $subdirs | first
    } else {
        let matched = ($subdirs | where ($it | path basename) =~ $'^(?:($app_name)|($binary))' | get -o 0)
        if ($matched | is-not-empty) { $matched } else { $temp_dir }
    }

    let bin_dir = ("~/.local/bin" | path expand)
    let app_dir = ("~/.local/share/applications" | path expand)
    let icon_dir = ("~/.local/share/icons/hicolor/scalable/apps" | path expand)

    mkdir $bin_dir $app_dir $icon_dir

    let binary_src = if (($base_dir | path join $binary) | path exists) and ((($base_dir | path join $binary) | path type) == "file") {
        $base_dir | path join $binary
    } else {
        let candidates = (glob $"($temp_dir)/**/($binary)" | where { |p| ($p | path type) == "file" })
        if ($candidates | is-not-empty) {
            $candidates | first
        } else {
            nu-fail $"Binary '($binary)' not found in extracted archive." -c "BINARY_NOT_FOUND"
            return false
        }
    }

    print $"(ansi green)Installing binary to ($bin_dir)/($binary)...(ansi reset)"
    install -m 755 $binary_src ($bin_dir | path join $binary)

    # Clean up stale cargo binary if present to avoid PATH shadowing/drift
    let cargo_bin = ($"~/.cargo/bin/($binary)" | path expand)
    if ($cargo_bin | path exists) {
        rm -f $cargo_bin
    }

    # Install desktop shortcut if present
    let desktop_file = if (($base_dir | path join $"packaging/applications/($binary).desktop") | path exists) {
        $base_dir | path join $"packaging/applications/($binary).desktop"
    } else {
        let candidates = (glob $"($temp_dir)/**/*.desktop" | where { |p| ($p | path type) == "file" })
        if ($candidates | is-not-empty) { $candidates | first } else { "" }
    }

    if ($desktop_file | is-not-empty) and ($desktop_file | path exists) {
        let target_desktop_name = ($desktop_file | path basename)
        print $"(ansi green)Installing desktop shortcut \(($target_desktop_name)\)...(ansi reset)"
        cp -f $desktop_file ($app_dir | path join $target_desktop_name)
    }

    # Install icon if present
    let icon_file = if (($base_dir | path join $"packaging/icons/($binary).svg") | path exists) {
        $base_dir | path join $"packaging/icons/($binary).svg"
    } else {
        let candidates = (glob $"($temp_dir)/**/*.svg" | where { |p| ($p | path type) == "file" })
        if ($candidates | is-not-empty) { $candidates | first } else { "" }
    }

    if ($icon_file | is-not-empty) and ($icon_file | path exists) {
        let target_icon_name = ($icon_file | path basename)
        print $"(ansi green)Installing icon \(($target_icon_name)\)...(ansi reset)"
        cp -f $icon_file ($icon_dir | path join $target_icon_name)
    }

    if (which update-desktop-database | is-not-empty) {
        update-desktop-database $app_dir
    }

    true
}

# Strategy: Desktop application bundle (e.g. Flutter/Electron/Firefox desktop apps)
def install-bundle-desktop [app_name: string, config: record, temp_dir: path] {
    let binary = ($config.binary? | default $app_name)
    let bin_name = ($config.bin_name? | default $binary)

    let subdirs = (ls $temp_dir | where type == "dir" | get name)
    let base_dir = if (($temp_dir | path join $binary) | path exists) and ((($temp_dir | path join $binary) | path type) == "file") {
        $temp_dir
    } else if ($subdirs | length) == 1 {
        $subdirs | first
    } else {
        let matched = ($subdirs | where ($it | path basename) =~ $'^(?:($app_name)|($binary))' | get -o 0)
        if ($matched | is-not-empty) { $matched } else { $temp_dir }
    }

    let bin_dir = ("~/.local/bin" | path expand)
    let target_dir = (get-bundle-dir $app_name $config)
    let app_dir = ("~/.local/share/applications" | path expand)
    let icon_dir = ("~/.local/share/icons/hicolor/scalable/apps" | path expand)

    mkdir $bin_dir $app_dir $icon_dir

    let binary_src = ($base_dir | path join $binary)
    if not ($binary_src | path exists) {
        nu-fail $"Binary '($binary)' not found in bundle archive." -c "BINARY_NOT_FOUND"
        return false
    }

    let items = (ls -a $base_dir | get name)
    let target_binary = ($target_dir | path join $binary)
    let writable = (is-path-writable $target_dir)

    print $"(ansi green)Installing application bundle to ($target_dir)...(ansi reset)"
    if $writable {
        if ($target_dir | path exists) {
            # Clear contents instead of unlinking target_dir so user-owned dirs under /opt stay intact
            ls -a $target_dir | get name | each { |p| rm -rf $p } | ignore
        } else {
            mkdir $target_dir
        }
        ^cp -a ...$items $target_dir
        chmod +x $target_binary
    } else {
        print $"(ansi yellow)Elevated permissions required for ($target_dir) [sudo required]...(ansi reset)"
        ^sudo rm -rf $target_dir
        ^sudo mkdir -p $target_dir
        ^sudo cp -a ...$items $target_dir
        ^sudo chmod +x $target_binary
    }

    # Electron bundles require root:root 4755 on chrome-sandbox when userns is restricted by AppArmor
    let sandbox_bin = ($target_dir | path join "chrome-sandbox")
    if ($sandbox_bin | path exists) {
        print $"(ansi green)Configuring SUID permissions on chrome-sandbox [sudo required]...(ansi reset)"
        ^sudo chown root:root $sandbox_bin
        ^sudo chmod 4755 $sandbox_bin
    }

    print $"(ansi green)Symlinking binary to ($bin_dir)/($bin_name)...(ansi reset)"
    ln -sf $target_binary ($bin_dir | path join $bin_name)

    # Install desktop shortcut: check bundle first or generate standard entry
    let desktop_candidates = (glob $"($target_dir)/**/*.desktop" | where { |p| ($p | path type) == "file" })
    let desktop_file = if ($desktop_candidates | is-not-empty) {
        $desktop_candidates | first
    } else {
        ""
    }

    if ($desktop_file | is-not-empty) and ($desktop_file | path exists) {
        let target_desktop_name = if $bin_name != $binary {
            $"($bin_name).desktop"
        } else {
            $desktop_file | path basename
        }
        print $"(ansi green)Installing desktop shortcut \(($target_desktop_name)\)...(ansi reset)"
        cp -f $desktop_file ($app_dir | path join $target_desktop_name)
    } else {
        let app_label = ($config.name? | default ($app_name | str capitalize))
        let app_desc = ($config.description? | default "")
        let app_cat = ($config.categories? | default "AudioVideo;Video;Player;")
        let app_wm = ($config.wm_class? | default ($app_label))
        let desktop_content = $"[Desktop Entry]
Type=Application
Name=($app_label)
Comment=($app_desc)
Exec=($bin_name) %u
Icon=($bin_name)
Terminal=false
Categories=($app_cat)
StartupNotify=true
StartupWMClass=($app_wm)
"
        print $"(ansi green)Creating desktop shortcut \(($bin_name).desktop\)...(ansi reset)"
        $desktop_content | save -f ($app_dir | path join $"($bin_name).desktop")
    }

    # Install icon (includes Mozilla/Zen default128.png fallback)
    let icon_candidates = (
        glob $"($target_dir)/**/($binary)_icon.svg"
        | append (glob $"($target_dir)/**/($binary).svg")
        | append (glob $"($target_dir)/**/*.svg")
        | append (glob $"($target_dir)/**/($binary)*.png")
        | append (glob $"($target_dir)/**/default128.png")
        | append (glob $"($target_dir)/**/default*.png")
        | where { |p| ($p | path type) == "file" }
    )

    if ($icon_candidates | is-not-empty) {
        let icon_file = ($icon_candidates | first)
        let ext = ($icon_file | path parse | get extension)
        let target_icon_name = $"($bin_name).($ext)"
        let target_icon_dir = if $ext == "svg" {
            $icon_dir
        } else if (($icon_file | path basename) =~ '128') {
            ("~/.local/share/icons/hicolor/128x128/apps" | path expand)
        } else {
            ("~/.local/share/icons/hicolor/512x512/apps" | path expand)
        }
        mkdir $target_icon_dir
        print $"(ansi green)Installing icon \(($target_icon_name)\)...(ansi reset)"
        cp -f $icon_file ($target_icon_dir | path join $target_icon_name)
    }

    if (which update-desktop-database | is-not-empty) {
        update-desktop-database $app_dir
    }

    true
}

# Strategy: Run internal installer script
def install-installer-script [app_name: string, config: record, temp_dir: path] {
    let script_name = ($config.script? | default "install.sh")
    let script_candidates = (glob $"($temp_dir)/**/($script_name)")

    if ($script_candidates | is-empty) {
        nu-fail $"Installer script '($script_name)' not found in extracted archive." -c "SCRIPT_NOT_FOUND"
        return false
    }

    let script_path = ($script_candidates | first)
    let install_dir = ($script_path | path dirname)

    print $"(ansi green)Running installer script \(($script_name)\)...(ansi reset)"
    let old_pwd = $env.PWD
    cd $install_dir

    bash $"./($script_name)"

    cd $old_pwd
    true
}

# Strategy: Direct binary installation
def install-binary [app_name: string, config: record, temp_dir: path] {
    let binary = ($config.binary? | default $app_name)
    let bin_name = ($config.bin_name? | default $binary)
    let bin_dir = ("~/.local/bin" | path expand)
    mkdir $bin_dir

    let binary_src = if (($temp_dir | path join $binary) | path exists) and ((($temp_dir | path join $binary) | path type) == "file") {
        $temp_dir | path join $binary
    } else {
        let candidates = (glob $"($temp_dir)/**/($binary)" | where { |p| ($p | path type) == "file" })
        if ($candidates | is-not-empty) { $candidates | first } else { "" }
    }

    if ($binary_src | is-empty) or not ($binary_src | path exists) {
        nu-fail $"Binary '($binary)' not found." -c "BINARY_NOT_FOUND"
        return false
    }

    print $"(ansi green)Installing binary to ($bin_dir)/($bin_name)...(ansi reset)"
    install -m 755 $binary_src ($bin_dir | path join $bin_name)
    true
}

# Strategy: Debian/Ubuntu package installation via apt
def install-deb [app_name: string, config: record, deb_path: path] {
    if not (has-binary apt) {
        nu-fail "apt package manager not found on this system. 'deb' strategy requires a Debian/Ubuntu-based distribution." -c "APT_NOT_FOUND"
        return false
    }

    print $"(ansi green)Installing package via apt [sudo required]...(ansi reset)"
    try {
        ^sudo apt install -y $deb_path
        true
    } catch {
        nu-fail $"Failed to install '($app_name)' package via apt." -c "APT_INSTALL_FAILED"
        false
    }
}

# Extracts non-deb archives into temp_dir and executes the configured installation strategy
def run-install-strategy [app_name: string, config: record, archive_path: path, temp_dir: path] {
    let is_deb = ($config.strategy == "deb" or $config.strategy == "apt")
    if not $is_deb {
        print $"(ansi green)Extracting archive...(ansi reset)"
        let extract_success = try {
            unpack-archive $archive_path $temp_dir
            true
        } catch {
            nu-fail $"Failed to extract archive '($archive_path)'." -c "EXTRACT_FAILED"
            false
        }

        if not $extract_success {
            return false
        }
    }

    match $config.strategy {
        "cargo_desktop" => { install-cargo-desktop $app_name $config $temp_dir },
        "bundle_desktop" | "flutter_desktop" => { install-bundle-desktop $app_name $config $temp_dir },
        "installer_script" => { install-installer-script $app_name $config $temp_dir },
        "binary" => { install-binary $app_name $config $temp_dir },
        "deb" | "apt" => { install-deb $app_name $config $archive_path },
        _ => {
            nu-fail $"Unknown installation strategy: '($config.strategy)'." -c "UNKNOWN_STRATEGY"
            false
        }
    }
}

# -----------------------------------------------------------------------------------------
# Updater Pipeline
# -----------------------------------------------------------------------------------------

# Internal updater routine for a single application
def update-single-app [
    app_name: string,
    pre_release: bool = false,
    dry_run: bool = false,
    force: bool = false,
    in_batch: bool = false,
    from_file?: path
] {
    let registry = (resolve-registry)
    if not ($app_name in $registry) {
        nu-fail $"Unknown application: '($app_name)'. Use 'update-app --list' to view supported applications." -c "APP_NOT_FOUND"
        return false
    }

    let config = ($registry | get $app_name)

    if ($from_file | is-not-empty) {
        let source_file = ($from_file | path expand)
        if not ($source_file | path exists) or (($source_file | path type) != "file") {
            nu-fail $"Local package file not found: '($source_file)'." -c "FILE_NOT_FOUND"
            return false
        }

        if $dry_run {
            print $"(ansi yellow)[dry-run] Would install ($app_name) from: ($source_file)(ansi reset)"
            print $"(ansi yellow)[dry-run] Strategy: ($config.strategy)(ansi reset)"
            print $"(ansi yellow)[dry-run] Would delete local file after successful install: ($source_file)(ansi reset)"
            return true
        }

        let temp_dir = (mktemp -d -t $"($app_name)-upgrade.XXXXXX")
        let install_ok = (run-install-strategy $app_name $config $source_file $temp_dir)
        print $"(ansi green)Cleaning up temporary files...(ansi reset)"
        rm -rf $temp_dir

        if $install_ok {
            rm -f $source_file
            print $"(ansi green)Removed source archive: ($source_file)(ansi reset)"
            print $"(ansi green)🎉 ($app_name) installation from local archive completed successfully!(ansi reset)"
            return true
        } else {
            return false
        }
    }

    let repo = ($config.repo? | default "")
    if ($repo | is-empty) {
        if $in_batch {
            print $"(ansi dark_gray)Skipping ($app_name): local-only recipe \(use 'update-app ($app_name) --from <path>'\).(ansi reset)"
            return true
        }
        nu-fail $"Application '($app_name)' has no 'repo' configured. Supply a local archive with 'update-app ($app_name) --from <path>'." -c "MISSING_REPO"
        return false
    }

    let asset_pattern = ($config.asset? | default "")
    if ($asset_pattern | is-empty) {
        nu-fail $"Application '($app_name)' has no 'asset' pattern configured." -c "MISSING_ASSET"
        return false
    }

    print $"(ansi yellow)Fetching ($app_name) release metadata from GitHub \(($repo)\)...(ansi reset)"
    let release = (fetch-release $repo $pre_release $config.tag?)
    if ($release | is-empty) {
        return false
    }

    let asset = (find-asset $release $asset_pattern)
    if ($asset | is-empty) {
        nu-fail $"No matching asset found in ($release.tag_name) matching '($asset_pattern)'." -c "ASSET_NOT_FOUND"
        return false
    }

    let installed_ver = (get-installed-version $app_name $config)
    let release_ver = (normalize-version $release.tag_name)
    let norm_installed = (if ($installed_ver | is-not-empty) { normalize-version $installed_ver } else { null })

    let is_rolling = ($config.rolling? | default false) or ($config.tag? | is-not-empty)
    let state_entry = (load-app-state | get -o $app_name)
    let app_present = (is-app-present $app_name $config $installed_ver)

    let state_matches = (
        $app_present and
        ($state_entry | is-not-empty) and
        ($state_entry.tag_name? == $release.tag_name) and
        ($state_entry.asset_id? == ($asset.id? | default null)) and
        ($state_entry.asset_updated_at? == ($asset.updated_at? | default null))
    )

    let ver_matches = (
        ($norm_installed | is-not-empty) and (
            $norm_installed == $release_ver or
            ($norm_installed | str replace -r '-[0-9]+$' '') == $release_ver
        )
    )

    let is_up_to_date = if $is_rolling {
        $state_matches or ((not ($config.rolling? | default false)) and $ver_matches)
    } else {
        $ver_matches
    }

    if $is_up_to_date and not $force {
        let display_ver = ($installed_ver | default $release.tag_name)
        if $dry_run {
            print $"(ansi cyan)[dry-run] ($app_name) is already up to date \(($display_ver)\). Would skip.(ansi reset)"
        } else {
            print $"(ansi cyan)✓ ($app_name) is already up to date \(($display_ver)\). Use --force to reinstall.(ansi reset)"
        }
        return true
    }

    print $"(ansi cyan)Found build: ($release.tag_name) \(Pre-release: ($release.prerelease)\)(ansi reset)"

    if $dry_run {
        print $"(ansi yellow)[dry-run] Would download: ($asset.browser_download_url)(ansi reset)"
        print $"(ansi yellow)[dry-run] Strategy: ($config.strategy)(ansi reset)"
        return true
    }

    let temp_dir = (mktemp -d -t $"($app_name)-upgrade.XXXXXX")
    let archive_path = ($temp_dir | path join $asset.name)

    print $"(ansi green)Downloading archive: ($asset.name)...(ansi reset)"
    let download_success = try {
        http get $asset.browser_download_url | save -f $archive_path
        true
    } catch {
        rm -rf $temp_dir
        nu-fail $"Failed to download archive from ($asset.browser_download_url)." -c "DOWNLOAD_FAILED"
        false
    }

    if not $download_success {
        return false
    }

    let install_ok = (run-install-strategy $app_name $config $archive_path $temp_dir)

    print $"(ansi green)Cleaning up temporary files...(ansi reset)"
    rm -rf $temp_dir

    if $install_ok {
        save-app-state $app_name $release $asset
        print $"(ansi green)🎉 ($app_name) \(($release.tag_name)\) update completed successfully!(ansi reset)"
        true
    } else {
        false
    }
}

# -----------------------------------------------------------------------------------------
# User Commands & Aliases
# -----------------------------------------------------------------------------------------

# Update an installed application or all configured applications from GitHub releases or a local archive
export def update-app [
    app?: string@"nu-complete apps" # Specific app to update (tab-completes from registry)
    --all (-a)                      # Update all applications enabled for this machine
    --pre-release (-p)              # Include pre-releases/testing builds
    --dry-run (-d)                  # Check release and download URL without installing
    --list (-l)                     # List all configured applications and device status
    --init                          # Initialize a local apps.toml template for this device
    --force (-f)                    # Force re-installation even if already up to date (or overwrite on --init)
    --from (-F): path               # Install from a local archive/.deb and delete it on success
] {
    if $init {
        init-device-config $force
        return
    }

    if ($from | is-not-empty) {
        if $all {
            nu-fail "Cannot combine --from with --all." -c "INVALID_ARGS"
            return
        }
        if ($app | is-empty) {
            nu-fail "Specify an application name when using --from (e.g. 'update-app antigravity --from ~/Downloads/Antigravity.tar.gz')." -c "INVALID_ARGS"
            return
        }
    }

    if $list or (($app | is-empty) and not $all) {
        let registry = (resolve-registry)
        let active = (get-active-apps)
        return (
            $registry
            | transpose app cfg
            | insert status { |row| if $row.app in $active { "enabled" } else { "available" } }
            | insert installed { |row| get-installed-version $row.app $row.cfg | default "-" }
            | insert repo { |row| $row.cfg.repo? | default "local" }
            | select app status installed repo cfg.strategy cfg.description?
            | rename app status installed repo strategy description
        )
    }

    if $all {
        let apps = (get-active-apps)
        if ($apps | is-empty) {
            nu-fail "No applications are currently enabled on this device. Run 'update-app --init' or edit ~/.config/nushell/apps.toml."
            return
        }

        mut results = []
        for a in $apps {
            print $"\n(ansi white_bold)========================================(ansi reset)"
            print $"(ansi white_bold)Updating ($a)...(ansi reset)"
            print $"(ansi white_bold)========================================(ansi reset)"
            let ok = try {
                update-single-app $a $pre_release $dry_run $force true
            } catch { |err|
                print -e $"(ansi red)Error updating ($a): ($err.msg)(ansi reset)"
                false
            }
            $results = ($results | append {
                app: $a,
                status: (if $ok { "Success" } else { "Failed" })
            })
        }
        print $"\n(ansi white_bold)Update Summary:(ansi reset)"
        return $results
    }

    if ($from | is-not-empty) {
        update-single-app $app $pre_release $dry_run $force false $from
    } else {
        update-single-app $app $pre_release $dry_run $force false
    }
}

# Backward-compatibility alias wrappers
export def update-spotifast [
    --pre-release (-p)
    --dry-run (-d)
    --force (-f)
] {
    update-app spotifast --pre-release=$pre_release --dry-run=$dry_run --force=$force
}

export def update-zapfast [
    --pre-release (-p)
    --dry-run (-d)
    --force (-f)
] {
    update-app zapfast --pre-release=$pre_release --dry-run=$dry_run --force=$force
}

export def update-aerion [
    --pre-release (-p)
    --dry-run (-d)
    --force (-f)
] {
    update-app aerion --pre-release=$pre_release --dry-run=$dry_run --force=$force
}
