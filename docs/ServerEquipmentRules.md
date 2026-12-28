# Server equipment rules

## Rule source and application timing

[ServerRules.lua](../Server/ServerRules.lua) reads `Settings.Get('SyncedBFSettings')` when a bot deploys.
The existing TONGA reflection interface supplies the applied BFV settings. Equipment groups come from the loaded
`GameConfigurations/CustomGamesWeaponSettings` asset. The plugin uses each weapon's `instanceGuid` to resolve its group.
It preserves the native database's classification of firearms, explosives, grenades, supplies, tools and other gadgets.

Tonga-Pilot saves edits locally, then submits the server settings with its **Start next round** request.
The plugin reads the engine's applied values at deployment. It has no access to the launcher's saved drafts.
Living bots retain their equipment. Level loading and `Server:RoundReset` invalidate the cached dependency database
and rule snapshot. A vehicle deployment checks the current applied snapshot again after its bundle finishes loading.

The independent bot behavior controls retain their existing immediate-application behavior.
Native game systems continue to own damage, health, tickets, vehicle generation and other gameplay effects.
This integration adds the checks needed by the plugin's own class selection and soldier equipment customization.

## Equipment validation

- Infantry classes use `Kit1Enabled` through `Kit4Enabled` for Assault, Medic, Support and Recon.
  Tanker and Pilot use `Kit5Enabled` and `Kit6Enabled`.
- The 24 `WeaponCategorySetting` values map to the corresponding reflected `Enable...` fields.
  `None` is disabled and `AlwaysAvailable` is enabled.
- The first GUID dependency group determines the base category and inverted dependency. Every matching additional
  dependency requires at least one enabled alternative. Additional dependencies also require an enabled base category.
  Enabled incompatible groups reject the weapon. This follows the native validator at `0x1409E71C0`.
- Unlisted GUIDs remain allowed, following native behavior. Names and slot numbers do not determine a weapon category.
- [Loadout.lua](../Server/Loadout.lua) filters all weapon-table parts, including fixed equipment and melee.
  Existing random choice preferences apply within the remaining legal candidates.
- Empty choices use the kit's own `No...` entry or the common `NoPrimaryWeapon`, `NoSecondaryWeapon`, `NoGadget1`,
  `NoGadget2`, `NoGrenadeWeapon` and `NoMeleeWeapon` assets. Fixed equipment slots without a dedicated empty asset
  use `NoGadget1`. The six common empty assets share the game's inert weapon blueprint.
- V9 `ApplyCustomization` only replaces supplied slots. Its `removeAllExistingWeapons` and `activeSlot` fields
  do not clear defaults. Explicit empty entries prevent a banned default from surviving soldier creation.
- The selected melee slot also controls melee input. Empty firearm slots are excluded from automatic gun selection.

Infantry, native transport deployment, Firestorm, tanker and pilot paths share the same loadout builder.
A missing settings API, incomplete settings, missing dependency asset or missing required safe replacement prevents
deployment. The warning is limited until the settings recover. The plugin does not fall back to an unchecked loadout.

## Completed offline verification

[The regression runner](../Tests/run_server_rules.py) compiles 76 plugin modules and executes 301 assertions against
the actual modules. Coverage includes every reflected category, six classes, both teams, native dependency semantics,
fixed items, all six empty assets, Firestorm, native infantry spawning, crew spawning, bundle-loading rule changes,
unavailable APIs, delayed assets and saved-draft versus next-round behavior.
The synthetic customization host deliberately retains omitted slots to reproduce V9's default-equipment behavior.
