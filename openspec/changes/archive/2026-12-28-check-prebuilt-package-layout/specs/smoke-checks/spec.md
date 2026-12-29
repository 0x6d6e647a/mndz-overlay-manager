# Spec Delta

## ADDED Requirements

### Requirement: Prebuilt packages are smoked for their install layout

Every package whose name ends in `-bin` SHALL get an offline `layout` check, without its definition asking for it. The check SHALL read Portage's record of the files that the tested version installed. It SHALL pass only when every ELF file is directly in `${EPREFIX}/usr/bin`, or in one folder of the package under `${EPREFIX}/usr/lib`, `${EPREFIX}/usr/libexec` or `${EPREFIX}/opt`. A package with a folder under `/opt` SHALL have no ELF file elsewhere.

#### Scenario: Packages that follow the rule

- **WHEN** a run tests `dev-lang/deno-bin`, `dev-util/kiro-cli-bin`, `net-analyzer/witen-warden-bin` or `dev-util/kiro-ide-bin` in its recorded layout
- **THEN** `layout` passes

#### Scenario: Program in another place

- **WHEN** a new version installs its program in `${EPREFIX}/usr/share/<name>`
- **THEN** `layout` fails and names the program
- **AND** the `version` check is unaffected

#### Scenario: App split between /opt and /usr

- **WHEN** a package installs a folder under `${EPREFIX}/opt` and another ELF file in `${EPREFIX}/usr/bin`
- **THEN** `layout` fails and names the file in `/usr/bin`

#### Scenario: New prebuilt package

- **WHEN** a package `dev-util/foo-bin` gets a smoke definition that does not mention the layout
- **THEN** its runs include the `layout` check

#### Scenario: No record

- **WHEN** the tested version's record of installed files cannot be read
- **THEN** `layout` fails instead of passing with nothing checked

### Requirement: The layout check rejects a needless or misnamed /opt folder

The `layout` check SHALL fail when the package's folder under `${EPREFIX}/opt` holds a single file, has a name with a character that the layout rule does not allow, or has no command of the same name in `${EPREFIX}/usr/bin`.

#### Scenario: Lone program under /opt

- **WHEN** a package installs one program as `${EPREFIX}/opt/foo/foo` or `${EPREFIX}/opt/bin/foo`, with no other file there
- **THEN** `layout` fails and says that a single program belongs in `/usr/bin`

#### Scenario: Folder not named after the command

- **WHEN** a package installs an app in `${EPREFIX}/opt/foo-desktop-bin` whose only command is `foo`
- **THEN** `layout` fails and names the folder

### Requirement: The layout check follows every command

The `layout` check SHALL fail when the package installs no command in `${EPREFIX}/usr/bin`, when a command is a link that does not lead to a file that can be executed, or when a command is a script that does not name the folder that holds the package's ELF files.

#### Scenario: Broken link

- **WHEN** a new version renames the app's program and `${EPREFIX}/usr/bin/<name>` still links to the old name
- **THEN** `layout` fails and names the command

#### Scenario: Script starts something else

- **WHEN** a prefix install's `${EPREFIX}/usr/bin/claude` is a script that does not name `${EPREFIX}/usr/libexec/claude-code-bin`
- **THEN** `layout` fails and names the script

#### Scenario: Second name for a program

- **WHEN** `dev-lang/bun-bin` installs `bunx` as a link to `bun-1.5.0` in the same folder
- **THEN** `layout` passes

## MODIFIED Requirements

### Requirement: grok-bot-bin smoke proves the binary loads

The `dev-util/grok-bot-bin` definition SHALL include an offline `loads` check, independent of its `layout` check. It SHALL run the installed `/opt/grok-bot/grok-bot` directly, not the `grok-bot` command, with the dynamic loader in trace mode. It SHALL pass only when that exits `0` and its output reports no missing library and no missing symbol version.

#### Scenario: Binary uses a loader that can load it

- **WHEN** `dev-util/grok-bot-bin` is tested and the binary's interpreter resolves every library and symbol version it needs
- **THEN** the `loads` check passes in native and prefix runs

#### Scenario: Host loader in a prefix

- **WHEN** a prefix install's `/opt/grok-bot/grok-bot` still names the host's loader, whose glibc is too old and which cannot see the prefix's libraries
- **THEN** the `loads` check fails, reporting `not found`
- **AND** the `layout` check is unaffected

#### Scenario: The command is a wrapper

- **WHEN** the installed `/usr/bin/grok-bot` is a shell wrapper
- **THEN** the `loads` check still traces `/opt/grok-bot/grok-bot` itself, not the shell
