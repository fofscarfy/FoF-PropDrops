#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

public Plugin:myinfo = {
	name = "Prop Drops",
	author = "Scarfy",
	description = "This causes crates (and other props) to drop weapons when they are destroyed.",
	version = "1.0",
	url = "http://www.example.com/"
};

#define MAX_TRACKED_ENTITIES 2048
#define HEIGHT_DIFF 25.0
#define FLOOR_SPACER 20.0

enum struct LootEntry {
    char drop[64];
    float weight;
}

enum struct LootTable {
    ArrayList entries;
    float totalWeight;
    char modelMatch[128];
    int minRolls;
    int maxRolls;
}

ArrayList g_lootTables;

ConVar g_enabled;
ConVar g_lootTablePreset;

bool g_wasPickedUp[2048];

Handle g_OnLootDrop;

/* Plugin starting and stopping logic */

public void OnPluginStart() {
    g_OnLootDrop = CreateGlobalForward(
        "OnPropLootDrop",
        ET_Event,
        Param_String,
        Param_Array,
        Param_Array
    );

    g_enabled = CreateConVar("propdrops_enabled", "1", "Enables the propdrops plugin");
    g_lootTablePreset = CreateConVar("propdrops_preset", "chaos", "Filename (lootTables_XXXX.txt) of the loot table preset to use.");

    g_enabled.AddChangeHook(OnEnableDisable);
    g_lootTablePreset.AddChangeHook(OnChangePreset);

    OnEnableDisable(g_enabled, "", "");
}

public void OnPluginEnd() {
    if (g_lootTables != null) DestroyLootTables(g_lootTables);
}

public void OnEnableDisable(ConVar convar, char[] oldValue, char[] newValue) {
    g_enabled.BoolValue ? OnEnable() : OnDisable();
}

public void OnChangePreset(ConVar convar, char[] oldValue, char[] newValue) {
    BuildLootTables();
}

public void OnEnable() {
    BuildLootTables();

    for (int i = MaxClients; i < MAX_TRACKED_ENTITIES; i++) {
        if (IsValidEntity(i)) {
            char classname[64];
            GetEntityClassname(i, classname, sizeof(classname));
            if (StrContains(classname, "prop_physics", false) != -1)
                RequestFrame(HookDrop, EntIndexToEntRef(i));
        }
    }
}

public void OnDisable() {
    DestroyLootTables(g_lootTables);
    delete g_OnLootDrop;
    g_OnLootDrop = null;
}

public void OnEntityCreated(int entity, const char[] classname) {
    if(entity < MaxClients || entity > MAX_TRACKED_ENTITIES) return;
    if(StrContains(classname, "prop_physics", false) == -1) return;
    RequestFrame(HookDrop, EntIndexToEntRef(entity));
}

public void HookDrop(int entity) {
    int ent = EntRefToEntIndex(entity);
    if (ent == -1) return;

    HookSingleEntityOutput(entity, "OnBreak", OnBreak);
}



/* Loot table management/SMC bullshit */

int g_currentTableIndex = -1;
ArrayList g_newLootTables;
int g_smcDepth;
bool g_inRoot;

public void DestroyLootTables(ArrayList tables) {
    if (tables == null) return;
    LootTable table;
    for (int i = 0; i < tables.Length; i++) {
        tables.GetArray(i, table, sizeof(table));
        delete table.entries;
    }
    delete tables;
}

public bool BuildLootTables() {
    char tableName[PLATFORM_MAX_PATH];
    GetConVarString(g_lootTablePreset, tableName, sizeof(tableName));

    LogMessage("Building loot table %s...", tableName);
    
    char tablePath[PLATFORM_MAX_PATH];
    BuildPath(Path_SM, tablePath, sizeof(tablePath), "configs/propdrops/LootTables_%s.txt", tableName);
    if (!FileExists(tablePath)) {
        LogError("Loot table file %s does not exist!", tablePath);
        return false;
    }

    SMCParser parser = SMC_CreateParser();
    parser.OnEnterSection = SMC_OnEnterSection;
    parser.OnLeaveSection = SMC_OnLeaveSection;
    parser.OnKeyValue = SMC_OnKeyValue;

    if (g_currentTableIndex != -1) g_currentTableIndex = -1;
    if (g_newLootTables != null) DestroyLootTables(g_newLootTables);
    g_newLootTables = new ArrayList(sizeof(LootTable));
    g_smcDepth = 0;
    g_inRoot = false;

    SMCError outSignal = parser.ParseFile(tablePath);
    delete parser;

    if (outSignal != SMCError_Okay) {
        LogError("Failed to parse loot table file %s! Error code: %d", tablePath, outSignal);
        DestroyLootTables(g_newLootTables);
        g_newLootTables = null;
        return false;
    }

    DestroyLootTables(g_lootTables);
    g_lootTables = g_newLootTables;
    g_newLootTables = null;

    return true;
}

public SMCResult SMC_OnEnterSection(SMCParser parser, const char[] name, bool opt_quotes) {
    // Enforcing no depth > 2
    if (++g_smcDepth > 2) return SMCParse_HaltFail;
    if (g_smcDepth == 1) {
        g_inRoot = StrEqual(name, "LootTables", false);
    }
    if (!g_inRoot) return SMCParse_Continue;

    LootTable table;
    strcopy(table.modelMatch, sizeof(table.modelMatch), name);
    table.entries = new ArrayList(sizeof(LootEntry));
    table.totalWeight = 0.0;
    table.minRolls = 1;
    table.maxRolls = 1;
    g_newLootTables.PushArray(table, sizeof(table));
    g_currentTableIndex = g_newLootTables.Length - 1;

    return SMCParse_Continue;
}

public SMCResult SMC_OnLeaveSection(SMCParser parser) {
    if (g_smcDepth == 2) g_currentTableIndex = -1;
    if (g_smcDepth-- == 1) g_inRoot = false;

    return SMCParse_Continue;
}

public SMCResult SMC_OnKeyValue(SMCParser parser, const char[] key, const char[] value, bool key_quotes, bool value_quotes) {
    if (!g_inRoot) return SMCParse_Continue;
    if (g_currentTableIndex == -1 || g_smcDepth != 2) {
        LogError("Key-value pair found outside of a section!");
        return SMCParse_HaltFail;
    }

    if (StrEqual(key, "num_rolls")) {
        LootTable table;
        g_newLootTables.GetArray(g_currentTableIndex, table, sizeof(table));

        // Format for number of rolls should be either `1` or `1:3`
        int splitIndex = StrContains(value, ":", true);
        if (splitIndex == -1) {
            int num = StringToInt(value);
            table.minRolls = num;
            table.maxRolls = num;
        } else {
            char splits[64];
            strcopy(splits, splitIndex + 1, value);
            table.minRolls = StringToInt(splits);

            strcopy(splits, sizeof(splits), value[splitIndex + 1]);
            table.maxRolls = StringToInt(splits);
        }

        g_newLootTables.SetArray(g_currentTableIndex, table, sizeof(table));

    } else {
        float weight = StringToFloat(value);
        if (weight <= 0.0) return SMCParse_Continue;

        LootEntry entry;
        strcopy(entry.drop, sizeof(entry.drop), key);
        entry.weight = weight;

        LootTable table;
        g_newLootTables.GetArray(g_currentTableIndex, table, sizeof(table));
        table.entries.PushArray(entry, sizeof(entry));
        table.totalWeight += weight;
        g_newLootTables.SetArray(g_currentTableIndex, table, sizeof(table));
    }

    return SMCParse_Continue;
}



/* Dropping Logic */

public int FindMatchingTableIndex(int entity) {
    if (!HasEntProp(entity, Prop_Data, "m_ModelName")) return -1;
    char modelName[PLATFORM_MAX_PATH];
    GetEntPropString(entity, Prop_Data, "m_ModelName", modelName, sizeof(modelName));

    LootTable table;
    int best = -1, bestLen = -1;

    for (int i = 0; i < g_lootTables.Length; i++) {
        g_lootTables.GetArray(i, table, sizeof(table));

        if (StrContains(modelName, table.modelMatch, false) != -1) {
            int len = strlen(table.modelMatch);
            if (len > bestLen) {
                bestLen = len;
                best = i;
            }
        }
    }

    return best;
}

public void OnBreak(const char[] output, int caller, int activator, float delay) {
    int lootTableIndex = FindMatchingTableIndex(caller);
    if (lootTableIndex == -1) {
        LogMessage("No matching loot table, not dropping!");
        return;
    }

    DataPack dp = new DataPack();

    dp.WriteCell(lootTableIndex);

    float origin[3], ang[3];
    GetEntPropVector(caller, Prop_Data, "m_vecAbsOrigin", origin);
    GetEntPropVector(caller, Prop_Data, "m_angAbsRotation", ang);
    dp.WriteFloat(origin[0]);
    dp.WriteFloat(origin[1]);
    dp.WriteFloat(origin[2]);
    dp.WriteFloat(ang[0]);
    dp.WriteFloat(ang[1]);
    dp.WriteFloat(ang[2]);

    RequestFrame(SpawnDrop, dp);
}

public void OnPickup(const char[] output, int caller, int activator, float delay) {
    g_wasPickedUp[caller] = true;
}

public Action Timer_DeleteUnclaimed(Handle timer, int entref) {
    int entity = EntRefToEntIndex(entref);
    if (IsValidEntity(entity) && !g_wasPickedUp[entity]) RemoveEntity(entity);

    return Plugin_Handled;
}



public void SpawnDrop(DataPack dp) {
    dp.Reset();

    int lootTableIndex = dp.ReadCell();
    char dropName[64];
    LootTable lootTable;
    g_lootTables.GetArray(lootTableIndex, lootTable, sizeof(lootTable));
    
    int numRolls = GetRandomInt(lootTable.minRolls, lootTable.maxRolls);
    
    float origin[3], ang[3];

    origin[0] = dp.ReadFloat();
    origin[1] = dp.ReadFloat();
    origin[2] = dp.ReadFloat();
    ang[0] = dp.ReadFloat();
    ang[1] = dp.ReadFloat();
    ang[2] = dp.ReadFloat();

    delete dp;

    float staticAng[3] = {0.0, 0.0, 90.0}; // In default case: Rotating to avoid odd vertical spawns
    float originHeight = origin[2] + FLOOR_SPACER; // Adding height to avoid floor spawn

    for (int i = 0; i < numRolls; i++) {
        SelectDrop(lootTableIndex, dropName, sizeof(dropName));
        if (dropName[0] == '\0') continue;

        // Spawning each drop at a different height
        if (numRolls == 1) {
            origin[2] = originHeight;
        } else {
            origin[2] = originHeight + HEIGHT_DIFF * (i / (numRolls - 1));
        }

        Action result;
        Call_StartForward(g_OnLootDrop);
        Call_PushString(dropName);
        Call_PushArray(origin, 3);
        Call_PushArray(ang, 3);
        Call_Finish(result);

        if (result >= Plugin_Handled) {
            continue;
        }

        int dropEnt = CreateEntityByName(dropName);
        if (dropEnt == -1) {
            LogError("Tried to spawn %s, but is invalid classname", dropName);
            continue;
        }

        DispatchKeyValueVector(dropEnt, "origin", origin);
        DispatchKeyValueVector(dropEnt, "angles", staticAng);
        DispatchSpawn(dropEnt);
        TeleportEntity(dropEnt, origin, staticAng, NULL_VECTOR);

        g_wasPickedUp[dropEnt] = false;
        CreateTimer(45.0, Timer_DeleteUnclaimed, EntIndexToEntRef(dropEnt));
        HookSingleEntityOutput(dropEnt, "OnPlayerPickup", OnPickup);
        HookSingleEntityOutput(dropEnt, "OnNPCPickup", OnPickup);
    }
}



public void SelectDrop(int lootTableIndex, char drop[64], int maxlen) {
    if (!g_enabled.BoolValue || g_lootTables == null) {
        // Shouldn't get here but just in case.
        if (!g_enabled.BoolValue) LogMessage("Trying to roll but plugin is disabled.");
        else if (g_lootTables == null) LogMessage("Trying to roll but no loot table.");
        strcopy(drop, maxlen, "");
        return;
    }

    if (lootTableIndex < 0 || lootTableIndex >= g_lootTables.Length) {
        LogMessage("Trying to roll but loot table index %d is out of bounds", lootTableIndex);
        strcopy(drop, maxlen, "");
        return;
    }

    LootTable table;
    g_lootTables.GetArray(lootTableIndex, table, sizeof(table));
    
    float weaponChoice = GetRandomFloat(0.0, table.totalWeight);

    LootEntry entry;
    for (int i = 0; i < table.entries.Length; i++) {
        table.entries.GetArray(i, entry, sizeof(entry));

        if (weaponChoice < entry.weight) {
            strcopy(drop, maxlen, entry.drop);
            return;
        }
        weaponChoice -= entry.weight;
    }
}