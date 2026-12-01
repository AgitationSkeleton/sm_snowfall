/**
 * sm_snowfall - snow falling over the map, on command or
 * automatically in December / January.
 *
 * Works on TF2 Classified and Team Fortress 2 alike (the same TF2-SDK client effects code).
 * Persists across map changes (OnConfigsExecuted), round restarts and the end of "waiting for
 * players" (teamplay_round_start / teamplay_restart_round, rebuilt after REBUILD_GAP), and anything
 * else that deletes the volumes (5 s self-heal).
 *
 * Two styles (sm_snowfall_style), each ONE func_precipitation simulated by every client with stock
 * materials (nothing to download):
 *
 *  1 = flakes (default): PRECIPITATION_TYPE_SNOWFALL, drifting snowflake sprites (CSnowFallManager)
 *      covering the whole map. This effect has no sky test, so it also snows indoors. The client only uses a volume whose renderable is in the player's PVS
 *      (CSnowFallManager::FindSnowVolumes -> IsRenderableInPVS), placed by the entity's MODEL
 *      bounds, not by the volume box. Giving the entity the world model crashed TF2C clients
 *      ("exhausted index range"), even one entity. So several entities share the whole-map box,
 *      each with one of the map's own small brush models (spawn rooms, doors, triggers...) spread
 *      over the map as "anchors": the snow runs whenever any anchor is in view.
 *  0 = streaks: PRECIPITATION_TYPE_SNOW over the whole map. The client only spawns a streak where a
 *      trace up from the player's height reaches sky (outdoors only), but this legacy type falls at
 *      the shared r_rainspeed / r_rainwidth / r_rainlength client cheat cvars (the snow values are
 *      commented out in every engine branch), so it looks like white rain.
 *
 * Shared mechanics (Source SDK 2013 / TF2C source: server/effects.cpp, client/c_effects.cpp):
 *  - CPrecipitation::Spawn needs a brush model: one of the map's own brush submodels ("*N") is
 *    borrowed; the entity is SOLID_NONE, then its networked collision box is set to the volume.
 *    TF2-branch clients rebuild the box from m_vecMinsPreScaled/MaxsPreScaled
 *    (RecvProxy_OBBMinsPreScaled -> SetCollisionBounds), so both pairs are set.
 *  - FL_EDICT_ALWAYS: the entity's PVS data was computed for the borrowed model, so it is sent to
 *    every client regardless.
 *  - particle precipitation (types 4-7) needs real brush volumes (it ray-traces the volume's
 *    collision mesh), which a plugin can't create, so it isn't used.
 */
#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

#define PLUGIN_VERSION "1.5.0"
// TF2C client: ~CClient_Precipitation() calls SnowFallManagerDestroy(), deleting the ONE global
// snowflake manager; volumes already registered are never re-added. A deletion processed after new
// volumes were created (reload, rebuild, reused entity slots) silently ends all snow for that player.
// So every rebuild removes first and creates only after this pause.
#define REBUILD_GAP 2.5
#define EFL_KILLME (1 << 0)
#define PRECIP_SNOW 1
#define PRECIP_SNOWFALL 3
#define NAME "sm_snowfall"

public Plugin myinfo =
{
	name = "Snowfall",
	author = "AgitationSkeleton",
	description = "Snowfall on command or automatically in December / January",
	version = PLUGIN_VERSION,
	url = "https://github.com/AgitationSkeleton/sm_snowfall"
};

ConVar g_cvMode, g_cvDecember, g_cvJanuary, g_cvDensity, g_cvSkipExisting, g_cvMonthOverride;
ConVar g_cvStyle, g_cvAnchors, g_cvOnly, g_cvTile;
ArrayList g_hSnow;          // entity refs of our precipitation entities
float g_flRemovedAt;        // GetGameTime() of our last entity removal (or of this plugin's load)
Handle g_hPending;          // the deferred creation timer
char g_sLastReason[96];

public void OnPluginStart()
{
	CreateConVar("sm_snowfall_version", PLUGIN_VERSION, "Snowfall version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
	g_cvMode = CreateConVar("sm_snowfall_mode", "2", "0 = off, 1 = always on, 2 = automatic (the months enabled below).", _, true, 0.0, true, 2.0);
	g_cvDecember = CreateConVar("sm_snowfall_december", "1", "Automatic mode: snow in December.", _, true, 0.0, true, 1.0);
	g_cvJanuary = CreateConVar("sm_snowfall_january", "1", "Automatic mode: snow in January.", _, true, 0.0, true, 1.0);
	g_cvStyle = CreateConVar("sm_snowfall_style", "1", "1 = drifting snowflakes over the whole map (indoors too), 0 = the engine's legacy snow streaks (outdoors only, but they look like white rain).", _, true, 0.0, true, 1.0);
	g_cvDensity = CreateConVar("sm_snowfall_density", "180", "Streak style only: density 1-254 (255 would draw the borrowed model).", _, true, 1.0, true, 254.0);
	g_cvAnchors = CreateConVar("sm_snowfall_anchors", "6", "Flake style: base layer - how many whole-map volumes, each carried by one of the map's brush models spread over the map (snow wherever any is in view).", _, true, 1.0, true, 16.0);
	g_cvTile = CreateConVar("sm_snowfall_tile", "512", "Flake style: density layer - size of the map tiles (units), each its own volume anchored to the nearest map brush. The client tries 500 flakes/s inside its active volumes and keeps those within 1024 units of the player, so small volumes near the player = denser snow. 0 = no tiles. Keep >= 450: the client uses at most 32 volumes at once.", _, true, 0.0, true, 4096.0);
	g_cvTile.AddChangeHook(OnRebuildSetting);
	g_cvAnchors.AddChangeHook(OnRebuildSetting);
	g_cvOnly = CreateConVar("sm_snowfall_only", "", "Testing: comma-separated SteamIDs ([U:1:n] or STEAM_X:Y:Z); when set, ONLY these players receive the snow entities (everyone else's client never sees them).", FCVAR_DONTRECORD);
	g_cvOnly.AddChangeHook(OnRebuildSetting);
	g_cvSkipExisting = CreateConVar("sm_snowfall_skip_existing", "1", "Leave maps that already have their own func_precipitation alone.", _, true, 0.0, true, 1.0);
	g_cvMonthOverride = CreateConVar("sm_snowfall_month_override", "0", "Testing: pretend it is this month (1-12) in automatic mode; 0 = the server's date.", FCVAR_DONTRECORD, true, 0.0, true, 12.0);
	g_cvMode.AddChangeHook(OnSettingChanged);
	g_cvDecember.AddChangeHook(OnSettingChanged);
	g_cvJanuary.AddChangeHook(OnSettingChanged);
	g_cvMonthOverride.AddChangeHook(OnSettingChanged);
	g_cvSkipExisting.AddChangeHook(OnSettingChanged);
	g_cvStyle.AddChangeHook(OnRebuildSetting);
	g_cvDensity.AddChangeHook(OnRebuildSetting);
	g_hSnow = new ArrayList();
	// A round restart (also the one ending "waiting for players") runs CleanUpMap, which deletes
	// every entity the map didn't place, ours included: rebuild once the new round has started.
	HookEvent("teamplay_round_start", Event_RoundStart, EventHookMode_PostNoCopy);
	HookEvent("teamplay_restart_round", Event_RoundStart, EventHookMode_PostNoCopy);
	RegAdminCmd("sm_snowfall", Cmd_Snowfall, ADMFLAG_CONFIG, "sm_snowfall [on|off|auto] - set or show the snowfall mode.");
	AutoExecConfig(true, "sm_snowfall");
	g_flRemovedAt = GetGameTime();   // a previous instance (reload) may just have removed its entities
	CreateTimer(1.0, Timer_Apply, _, TIMER_FLAG_NO_MAPCHANGE);   // late load / reload mid-map
	CreateTimer(5.0, Timer_Keep, _, TIMER_REPEAT);
}

public void OnMapStart()
{
	g_hSnow.Clear();
	g_flRemovedAt = GetGameTime();   // also called for a late load mid-map, right after a reload removed the old volumes
	g_hPending = null;       // TIMER_FLAG_NO_MAPCHANGE timers died with the old map
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	// the cleanup just deleted our volumes: on clients that destroys the snowflake manager, so the
	// new ones must arrive in a later update than the deletions (same gap as our own rebuilds)
	if (g_hSnow.Length > 0)
	{
		g_hSnow.Clear();
		g_flRemovedAt = GetGameTime();
	}
	RequestFrame(Frame_Apply);   // after the cleanup has finished
}

public void OnConfigsExecuted()
{
	Apply();
}

public void OnPluginEnd()
{
	RemoveSnow();
}

public void OnSettingChanged(ConVar cv, const char[] oldValue, const char[] newValue)
{
	Apply();
}

/** Style, density and volume settings are read when the entities are created: rebuild. */
public void OnRebuildSetting(ConVar cv, const char[] oldValue, const char[] newValue)
{
	RemoveSnow();
	Apply();                     // waits REBUILD_GAP after the removal by itself
}

public void Frame_Apply(any unused)
{
	Apply();
}

public Action Timer_Apply(Handle timer)
{
	Apply();
	return Plugin_Stop;
}

/** Re-assert "always transmit": some engine paths recompute an entity's transmit state. */
public Action Timer_Keep(Handle timer)
{
	// anything that removed our entities (a cleanup we didn't see): put the snow back
	if (Wanted() && !Snowing() && g_hSnow.Length > 0)
	{
		g_hSnow.Clear();
		g_flRemovedAt = GetGameTime();
		Apply();
	}
	for (int i = 0; i < g_hSnow.Length; i++)
	{
		int e = EntRefToEntIndex(g_hSnow.Get(i));
		if (e > 0)
			SetTransmitMode(e);
	}
	return Plugin_Continue;
}

/** Always sent to everyone, unless sm_snowfall_only limits it (then SDKHooks' SetTransmit decides). */
void SetTransmitMode(int e)
{
	char only[8];
	g_cvOnly.GetString(only, sizeof(only));
	if (only[0])
		SetEdictFlags(e, (GetEdictFlags(e) & ~FL_EDICT_ALWAYS) | FL_EDICT_FULLCHECK);
	else
		SetEdictFlags(e, GetEdictFlags(e) | FL_EDICT_ALWAYS);
}

public Action Hook_SetTransmit(int entity, int client)
{
	char only[512];
	g_cvOnly.GetString(only, sizeof(only));
	if (!only[0])
		return Plugin_Continue;
	char id3[32], id2[32];
	if (!GetClientAuthId(client, AuthId_Steam3, id3, sizeof(id3)) || !GetClientAuthId(client, AuthId_Steam2, id2, sizeof(id2)))
		return Plugin_Handled;
	return (StrContains(only, id3, false) != -1 || StrContains(only, id2, false) != -1) ? Plugin_Continue : Plugin_Handled;
}

int CurrentMonth()
{
	int o = g_cvMonthOverride.IntValue;
	if (o >= 1 && o <= 12)
		return o;
	char m[4];
	FormatTime(m, sizeof(m), "%m");
	return StringToInt(m);
}

bool Wanted()
{
	switch (g_cvMode.IntValue)
	{
		case 0: return false;
		case 1: return true;
	}
	int month = CurrentMonth();
	return (month == 12 && g_cvDecember.BoolValue) || (month == 1 && g_cvJanuary.BoolValue);
}

bool Snowing()
{
	for (int i = 0; i < g_hSnow.Length; i++)
		if (EntRefToEntIndex(g_hSnow.Get(i)) > 0)
			return true;
	return false;
}

void Apply()
{
	if (!Wanted())
	{
		RemoveSnow();
		return;
	}
	if (Snowing())
		return;
	g_hSnow.Clear();   // refs left from entities a round cleanup deleted
	float wait = g_flRemovedAt + REBUILD_GAP - GetGameTime();
	if (wait > 0.0)
	{
		if (g_hPending == null)
			g_hPending = CreateTimer(wait, Timer_Pending, _, TIMER_FLAG_NO_MAPCHANGE);
		return;
	}
	CreateSnow();
}

public Action Timer_Pending(Handle timer)
{
	g_hPending = null;
	Apply();
	return Plugin_Stop;
}

void RemoveSnow()
{
	if (g_hSnow.Length > 0)
		g_flRemovedAt = GetGameTime();
	for (int i = 0; i < g_hSnow.Length; i++)
	{
		int e = EntRefToEntIndex(g_hSnow.Get(i));
		if (e > 0)
			RemoveEntity(e);
	}
	g_hSnow.Clear();
}

/** The map's own precipitation (not ours - also not one of ours still being removed this frame), or -1. */
int MapPrecipitation()
{
	int e = -1;
	char name[32];
	while ((e = FindEntityByClassname(e, "func_precipitation")) != -1)
	{
		// UTIL_Remove clears the name and marks EFL_KILLME until the end of the frame
		if (GetEntProp(e, Prop_Data, "m_iEFlags") & EFL_KILLME)
			continue;
		GetEntPropString(e, Prop_Data, "m_iName", name, sizeof(name));
		if (!StrEqual(name, NAME))
			return e;
	}
	return -1;
}

/**
 * A brush submodel name ("*N") the map already has, for CPrecipitation::Spawn's SetModel. Never the
 * world model: as a precipitation entity's model it crashed TF2C clients ("exhausted index range").
 * Alpha < 255 with kRenderEnvironmental keeps the borrowed brush undrawn (RENDER_GROUP_OTHER).
 */
bool FindBrushModel(char[] out, int maxlen)
{
	int max = GetMaxEntities();
	char model[PLATFORM_MAX_PATH];
	for (int e = MaxClients + 1; e < max; e++)
	{
		if (!IsValidEntity(e) || !HasEntProp(e, Prop_Data, "m_ModelName"))
			continue;
		GetEntPropString(e, Prop_Data, "m_ModelName", model, sizeof(model));
		if (model[0] == '*' && model[1] != '0' && model[1] != '\0')
		{
			strcopy(out, maxlen, model);
			return true;
		}
	}
	return false;
}


/**
 * Up to sm_snowfall_anchors distinct brush submodels, spread over the map (greedy farthest-point
 * pick on their centres), so wherever a player stands one of them is likely in their PVS.
 */
/** Every distinct brush submodel ("*N", not the world) with its centre. */
void CollectBrushes(ArrayList names, ArrayList centres)
{
	int max = GetMaxEntities();
	char model[PLATFORM_MAX_PATH];
	for (int e = MaxClients + 1; e < max; e++)
	{
		if (!IsValidEntity(e) || !HasEntProp(e, Prop_Data, "m_ModelName") || !HasEntProp(e, Prop_Send, "m_vecMins"))
			continue;
		GetEntPropString(e, Prop_Data, "m_ModelName", model, sizeof(model));
		if (model[0] != '*' || model[1] == '0' || model[1] == '\0' || strlen(model) > 15 || names.FindString(model) != -1)
			continue;
		float o[3], mn[3], mx[3], c[3];
		GetEntPropVector(e, Prop_Data, "m_vecAbsOrigin", o);
		GetEntPropVector(e, Prop_Send, "m_vecMins", mn);
		GetEntPropVector(e, Prop_Send, "m_vecMaxs", mx);
		for (int k = 0; k < 3; k++)
			c[k] = o[k] + (mn[k] + mx[k]) * 0.5;
		names.PushString(model);
		centres.PushArray(c);
	}
}

ArrayList FindAnchors(ArrayList names, ArrayList centres)
{
	char model[16];
	ArrayList pick = new ArrayList(ByteCountToCells(16));
	int want = g_cvAnchors.IntValue;
	if (names.Length == 0)
		return pick;
	bool[] used = new bool[names.Length];
	float[] dist = new float[names.Length];
	for (int i = 0; i < names.Length; i++)
		dist[i] = 1.0e30;
	int cur = 0;
	while (pick.Length < want && pick.Length < names.Length)
	{
		used[cur] = true;
		names.GetString(cur, model, sizeof(model));
		pick.PushString(model);
		float c0[3];
		centres.GetArray(cur, c0);
		int best = -1;
		float bd = -1.0;
		for (int i = 0; i < names.Length; i++)
		{
			if (used[i])
				continue;
			float ci[3];
			centres.GetArray(i, ci);
			float d = GetVectorDistance(c0, ci, true);
			if (d < dist[i])
				dist[i] = d;
			if (dist[i] > bd)
			{
				bd = dist[i];
				best = i;
			}
		}
		if (best == -1)
			break;
		cur = best;
	}
	return pick;
}

int SpawnPrecip(const char[] brush, int type, int alpha, const float mins[3], const float maxs[3])
{
	int e = CreateEntityByName("func_precipitation");
	if (e == -1)
		return -1;
	char t[4], amt[8];
	IntToString(type, t, sizeof(t));
	IntToString(alpha, amt, sizeof(amt));
	DispatchKeyValue(e, "targetname", NAME);
	DispatchKeyValue(e, "model", brush);
	DispatchKeyValue(e, "preciptype", t);
	DispatchKeyValue(e, "renderamt", amt);
	DispatchKeyValue(e, "rendercolor", "255 255 255");
	DispatchSpawn(e);
	ActivateEntity(e);
	float zero[3];
	TeleportEntity(e, zero, NULL_VECTOR, NULL_VECTOR);
	if (HasEntProp(e, Prop_Send, "m_vecMinsPreScaled"))
	{
		SetEntPropVector(e, Prop_Send, "m_vecMinsPreScaled", mins);
		SetEntPropVector(e, Prop_Send, "m_vecMaxsPreScaled", maxs);
	}
	SetEntPropVector(e, Prop_Send, "m_vecMins", mins);
	SetEntPropVector(e, Prop_Send, "m_vecMaxs", maxs);
	SetTransmitMode(e);
	SDKHook(e, SDKHook_SetTransmit, Hook_SetTransmit);
	g_hSnow.Push(EntIndexToEntRef(e));
	return e;
}

void CreateSnow()
{
	if (g_cvSkipExisting.BoolValue && MapPrecipitation() != -1)
	{
		strcopy(g_sLastReason, sizeof(g_sLastReason), "the map has its own precipitation");
		LogMessage("map has its own func_precipitation: no extra snow");
		return;
	}
	char brush[PLATFORM_MAX_PATH];
	if (!FindBrushModel(brush, sizeof(brush)))
	{
		strcopy(g_sLastReason, sizeof(g_sLastReason), "the map has no brush model to borrow");
		LogMessage("map has no brush submodel to borrow: no snow");
		return;
	}
	float mins[3], maxs[3];
	GetEntPropVector(0, Prop_Send, "m_WorldMins", mins);
	GetEntPropVector(0, Prop_Send, "m_WorldMaxs", maxs);
	if (g_cvStyle.IntValue == 0)
	{
		if (SpawnPrecip(brush, PRECIP_SNOW, g_cvDensity.IntValue, mins, maxs) == -1)
			LogError("this game has no func_precipitation");
		else
			LogMessage("snow on: streaks, whole world, borrowed %s", brush);
		g_sLastReason[0] = '\0';
		return;
	}
	ArrayList names = new ArrayList(ByteCountToCells(16));
	ArrayList centres = new ArrayList(3);
	CollectBrushes(names, centres);
	char a[16];
	// density layer first (the client keeps the first 32 active volumes, in creation order):
	// map tiles, each anchored to the nearest brush so it counts as "in view" near that tile
	int tiles = 0;
	float t = g_cvTile.FloatValue;
	if (t > 0.0 && names.Length > 0)
	{
		int nx = RoundToCeil((maxs[0] - mins[0]) / t), ny = RoundToCeil((maxs[1] - mins[1]) / t);
		while (nx * ny > 160)          // huge maps: bigger tiles, bounded entity count
		{
			t *= 1.25;
			nx = RoundToCeil((maxs[0] - mins[0]) / t);
			ny = RoundToCeil((maxs[1] - mins[1]) / t);
		}
		for (int ix = 0; ix < nx; ix++)
		{
			for (int iy = 0; iy < ny; iy++)
			{
				float bmin[3], bmax[3];
				bmin[0] = mins[0] + float(ix) * t;
				bmin[1] = mins[1] + float(iy) * t;
				bmin[2] = mins[2];
				bmax[0] = bmin[0] + t;
				bmax[1] = bmin[1] + t;
				bmax[2] = maxs[2];
				float cx = bmin[0] + t * 0.5, cy = bmin[1] + t * 0.5;
				int best = 0;
				float bd = 1.0e30;
				for (int i = 0; i < centres.Length; i++)
				{
					float c[3];
					centres.GetArray(i, c);
					float d = (c[0] - cx) * (c[0] - cx) + (c[1] - cy) * (c[1] - cy);
					if (d < bd)
					{
						bd = d;
						best = i;
					}
				}
				names.GetString(best, a, sizeof(a));
				if (SpawnPrecip(a, PRECIP_SNOWFALL, 254, bmin, bmax) != -1)
					tiles++;
			}
		}
	}
	// base layer: whole-map volumes on brushes spread over the map (alpha < 255: never drawn)
	ArrayList anchors = FindAnchors(names, centres);
	int made = 0;
	for (int i = 0; i < anchors.Length; i++)
	{
		anchors.GetString(i, a, sizeof(a));
		if (SpawnPrecip(a, PRECIP_SNOWFALL, 254, mins, maxs) != -1)
			made++;
	}
	delete anchors;
	delete names;
	delete centres;
	LogMessage("snow on: flakes, %d map tile(s) of %.0f units + %d whole-map volume(s)", tiles, t, made);
	g_sLastReason[0] = '\0';
}

public Action Cmd_Snowfall(int client, int args)
{
	if (args >= 1)
	{
		char a[8];
		GetCmdArg(1, a, sizeof(a));
		if (StrEqual(a, "on", false))
			g_cvMode.IntValue = 1;
		else if (StrEqual(a, "off", false))
			g_cvMode.IntValue = 0;
		else if (StrEqual(a, "auto", false))
			g_cvMode.IntValue = 2;
		else
		{
			ReplyToCommand(client, "[Snowfall] usage: sm_snowfall [on|off|auto]");
			return Plugin_Handled;
		}
	}
	static const char modes[][] = { "off", "on", "auto" };
	int n = 0;
	for (int i = 0; i < g_hSnow.Length; i++)
		if (EntRefToEntIndex(g_hSnow.Get(i)) > 0)
			n++;
	ReplyToCommand(client, "[Snowfall] mode %s, style %s, month %d, snowing: %s%s%s", modes[g_cvMode.IntValue],
		g_cvStyle.IntValue == 0 ? "streaks" : "flakes", CurrentMonth(), n > 0 ? "yes" : "no",
		(n == 0 && g_sLastReason[0]) ? " - " : "", n == 0 ? g_sLastReason : "");
	return Plugin_Handled;
}
