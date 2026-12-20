/**
 * vim: set ts=4 sw=4 tw=99 noet:
 * =============================================================================
 * Votes_s2m
 * Copyright (C) 2026 Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl.
 * =============================================================================
 *
 * This program is free software; you can redistribute it and/or modify it under
 * the terms of the GNU General Public License, version 3.0, as published by the
 * Free Software Foundation.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
 * FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more
 * details.
 *
 * You should have received a copy of the GNU General Public License along with
 * this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * As a special exception, Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl gives
 * you permission to link the code of this program (as well as its derivative
 * works) to "Counter-Strike 2," "Source 2," "Steam," and any Game MODs or
 * server software running on software by Valve Corporation. You must obey the
 * GNU General Public License in all respects for all other code used.
 *
 * Additionally, this exception applies to all derivative works unless
 * otherwise stated in LICENSE.txt.
 *
 * Authors:
 *   - Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl
 *
 * Project: Votes_s2m
 */

/*
 * Votes on Source2Mod, in SourcePawn: what SourceMod's basevotes does.
 *
 *   vote <question> [answer] ...   -> a question, Yes / No or up to 5 answers
 *   votekick <target> [reason]     -> Yes / No; passes: the player is kicked
 *   voteban <target> [reason]      -> Yes / No; passes: banned for Ban/Minutes
 *                                     through the "ban" command (Bans_s2m)
 *   votemap <map> [map] ...        -> one map: Yes / No, more: pick one;
 *                                     passes: the map changes
 *   cancelvote                     -> ends the running vote, no result
 *
 * A vote is a center menu every human player gets; it ends when everybody
 * voted or after Votes/Duration seconds. It passes when its share of the
 * votes cast reaches the percentage of its kind. One vote at a time, and
 * Votes/Delay seconds between two.
 */

#include <source2mod/api>
#undef REQUIRE_PLUGIN
#include <customhudmanager>
#define REQUIRE_PLUGIN

// Generated from plugin-metadata.json by tools/version_gen.py.
#include "version_gen"

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
	name = PLUGIN_DISPLAY_NAME,
	author = PLUGIN_AUTHOR,
	description = PLUGIN_DESCRIPTION,
	version = PLUGIN_FULL_VERSION,
	url = PLUGIN_URL
};

#define MAX_PLAYERS 64
#define MAX_NAME_LENGTH 128
#define MAX_ANSWERS 5
#define NO_VOTE -1

#define PERM_VOTE   "admin.vote"
#define PERM_KICK   "admin.vote.kick"
#define PERM_BAN    "admin.vote.ban"

enum VoteKind
{
	Vote_None = 0,
	Vote_Custom,
	Vote_Kick,
	Vote_Ban,
	Vote_Map
};

/* ============================================================================
 *   Config (configs/votes/config.json)
 * ========================================================================== */

enum struct Settings
{
	int duration;
	int delay;
	float kickPercent;
	float banPercent;
	int banMinutes;
	float mapPercent;
	bool activityNames;
	bool hudEnabled;        // master toggle for CustomhudManager integration
	bool hudVoteMenu;       // use Panorama HUD for vote menus (false: CenterHtmlMenu)
	bool hudTimer;          // show live vote timer widget
	bool hudToasts;         // show vote cast / cancel toasts
	bool hudAnnouncements;  // show vote result banner
}

Settings g_Settings;

/* ============================================================================
 *   The running vote
 * ========================================================================== */

VoteKind g_Kind = Vote_None;
CenterHtmlMenu g_Menu = null;
CustomHudMenu g_HudMenu = null;
bool g_HudLoaded;
int g_SecondsLeft;
Source2ModTimer g_TickTimer;
bool g_TickRunning;
Source2ModTimer g_Timer;
float g_LastVoteEnd = -1000.0;

char g_Question[256];
ArrayList g_Answers;            // the options' texts (for a custom vote and a map vote)
bool g_YesNo;                   // the options are Yes / No

// kick / ban: who, by user id (a slot may change hands while the vote runs)
int g_TargetUserId;
char g_TargetName[MAX_NAME_LENGTH];
char g_Reason[128];

int g_Choice[MAX_PLAYERS];       // the option each slot picked, NO_VOTE for none
int g_ChoiceUser[MAX_PLAYERS];   // whose the choice is (user id + 1, 0 for nobody)

public void OnPluginStart()
{
	Source2ModTranslations.LoadPhraseFile("common.phrases");
	Source2ModTranslations.LoadPhraseFile("votes.phrases");

	g_Answers = new ArrayList(PLATFORM_MAX_PATH);
	RegisterConfig();

	RegisterVoteCommand("vote", Cmd_Vote, PERM_VOTE);
	RegisterVoteCommand("votekick", Cmd_VoteKick, PERM_KICK);
	RegisterVoteCommand("voteban", Cmd_VoteBan, PERM_BAN);
	RegisterVoteCommand("votemap", Cmd_VoteMap, PERM_VOTE);
	RegisterVoteCommand("cancelvote", Cmd_CancelVote, PERM_VOTE);

	g_HudLoaded = Source2ModNatives.LibraryExists("CustomHud");
	Source2ModApi.Log("[Votes] Loaded (CustomHud library=%s, hud=%s, menu=%s, timer=%s)", g_HudLoaded ? "present" : "absent", g_Settings.hudEnabled ? "enabled" : "disabled", g_Settings.hudVoteMenu ? "panorama" : "html", g_Settings.hudTimer ? "on" : "off");
}

public void OnPluginEnd()
{
	EndMenu();
}

public void OnLibraryAdded(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = true;
		Source2ModApi.Log("[Votes] CustomHud library detected; Panorama vote menu/timer active");
	}
}

public void OnLibraryRemoved(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = false;
		g_HudMenu = null;
		Source2ModApi.Log("[Votes] CustomHud library removed; falling back to CenterHtmlMenu");
	}
}

bool HasHud()
{
	return g_Settings.hudEnabled && g_HudLoaded && CustomHud.IsAvailable();
}

HudColor VoteColor()
{
	if (g_Kind == Vote_Kick || g_Kind == Vote_Ban)
		return HudColor_Red;
	if (g_Kind == Vote_Map)
		return HudColor_Gold;
	return HudColor_Blue;
}

void UpdateVoteTimerAll()
{
	if (!HasHud() || !g_Settings.hudTimer)
		return;
	int voters, voted;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (!IsVoter(i))
			continue;
		voters++;
		if (ChoiceOf(i) != NO_VOTE)
			voted++;
	}
	char tag[24], timeStr[16], subStr[32];
	if (g_Kind == Vote_Kick) Source2ModUtils.Copy(tag, sizeof(tag), "VOTE KICK");
	else if (g_Kind == Vote_Ban) Source2ModUtils.Copy(tag, sizeof(tag), "VOTE BAN");
	else if (g_Kind == Vote_Map) Source2ModUtils.Copy(tag, sizeof(tag), "VOTE MAP");
	else Source2ModUtils.Copy(tag, sizeof(tag), "VOTE");
	Source2ModApi.Format(timeStr, sizeof(timeStr), "0:%02d", g_SecondsLeft > 0 ? g_SecondsLeft : 0);
	Source2ModApi.Format(subStr, sizeof(subStr), "%d / %d VOTED", voted, voters);
	HudColor color = g_SecondsLeft <= 5 ? HudColor_Red : VoteColor();
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		if (IsVoter(i))
			CustomHud.ShowTimer(CPlayerSlot(i), tag, timeStr, subStr, color);
}

void HideVoteTimerAll()
{
	if (!HasHud())
		return;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		if (IsVoter(i))
			CustomHud.HideTimer(CPlayerSlot(i));
}

public void Timer_VoteTick(any data)
{
	if (g_Kind == Vote_None)
	{
		g_TickRunning = false;
		return;
	}
	g_SecondsLeft--;
	if (g_SecondsLeft > 0)
		UpdateVoteTimerAll();
}

// The bare name, as Source2Mod plugins name their commands ("vote", "!vote").
// A name the engine (or another plugin) already has is registered as
// sm_<name> instead: on the console that full name, in chat "!<name>" all the
// same -- the core takes a chat command without its sm_ prefix. A name of
// ours from before a hot reload is ours, not taken.
void RegisterVoteCommand(const char[] name, Source2ModChatHandler handler, const char[] permission)
{
	if (Source2ModCommands.Exists(name, true) && !IsOwnCommand(name))
	{
		char prefixed[64];
		Source2ModApi.Format(prefixed, sizeof(prefixed), "sm_%s", name);
		Source2ModCommands.RegisterConCommand(prefixed, handler, permission);
	}
	else
		Source2ModCommands.RegisterConCommand(name, handler, permission);
}

// Ours from before a hot reload: the core keeps the ConCommand and hands it
// back; its help text says so ("Registered command: <name>").
bool IsOwnCommand(const char[] name)
{
	char help[128], expected[128];
	int flags[2];
	if (!Source2ModCommands.GetInfo(name, help, sizeof(help), flags))
		return false;
	Source2ModApi.Format(expected, sizeof(expected), "Registered command: %s", name);
	return Source2ModUtils.Equal(help, expected);
}

void RegisterConfig()
{
	Source2ModConfigDefaults defaults = new Source2ModConfigDefaults();
	defaults.AddInt("/Votes/Duration", 20, "Seconds a vote runs at most (it ends sooner when everybody voted)");
	defaults.AddInt("/Votes/Delay", 30, "Seconds after a vote before the next one may start");
	defaults.AddFloat("/Kick/Percent", 0.60, "Share of the votes cast a vote kick needs (0.60 = 60 %)");
	defaults.AddFloat("/Ban/Percent", 0.60, "Share of the votes cast a vote ban needs");
	defaults.AddInt("/Ban/Minutes", 30, "How long a vote ban bans");
	defaults.AddFloat("/Map/Percent", 0.60, "Share of the votes cast the winning map needs");
	defaults.AddBool("/Activity/ShowNames", true, "Name the admin who started a vote (false: \"ADMIN\")");
	defaults.AddBool("/Hud/Enabled", true, "Enable optional CustomhudManager integration");
	defaults.AddBool("/Hud/VoteMenu", true, "Use Panorama HUD for vote menus (false: CenterHtmlMenu)");
	defaults.AddBool("/Hud/Timer", true, "Show live Panorama vote countdown timer");
	defaults.AddBool("/Hud/Toasts", true, "Show vote cast and cancel Panorama toast cards");
	defaults.AddBool("/Hud/Announcements", true, "Show vote result Panorama announcement banner");

	// The handle lives as long as the plugin; OnConfig gets it on every reload.
	defaults.Register("config", OnConfig);
	delete defaults;
}

public void OnConfig(Source2ModConfig config, ConfigChange reason)
{
	g_Settings.duration = Clamp(CfgInt(config, "/Votes/Duration", 20), 5, 300);
	g_Settings.delay = Clamp(CfgInt(config, "/Votes/Delay", 30), 0, 3600);
	g_Settings.kickPercent = ClampF(CfgFloat(config, "/Kick/Percent", 0.60));
	g_Settings.banPercent = ClampF(CfgFloat(config, "/Ban/Percent", 0.60));
	g_Settings.banMinutes = Clamp(CfgInt(config, "/Ban/Minutes", 30), 0, 525600);
	g_Settings.mapPercent = ClampF(CfgFloat(config, "/Map/Percent", 0.60));
	g_Settings.activityNames = CfgBool(config, "/Activity/ShowNames", true);
	g_Settings.hudEnabled = CfgBool(config, "/Hud/Enabled", true);
	g_Settings.hudVoteMenu = CfgBool(config, "/Hud/VoteMenu", true);
	g_Settings.hudTimer = CfgBool(config, "/Hud/Timer", true);
	g_Settings.hudToasts = CfgBool(config, "/Hud/Toasts", true);
	g_Settings.hudAnnouncements = CfgBool(config, "/Hud/Announcements", true);
}

bool CfgBool(Source2ModConfig config, const char[] pointer, bool def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsBool(def) : def;
}

int CfgInt(Source2ModConfig config, const char[] pointer, int def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsInt(def) : def;
}

float CfgFloat(Source2ModConfig config, const char[] pointer, float def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsFloat(def) : def;
}

int Clamp(int value, int lo, int hi)
{
	return value < lo ? lo : (value > hi ? hi : value);
}

float ClampF(float value)
{
	return value < 0.0 ? 0.0 : (value > 1.0 ? 1.0 : value);
}

/* ============================================================================
 *   Players
 * ========================================================================== */

CCSPlayerController Player(int slot)
{
	if (slot < 0 || slot >= MAX_PLAYERS)
		return view_as<CCSPlayerController>(NULL_ENTITY);
	return CCSPlayerController.FromSlot(CPlayerSlot(slot));
}

// A human in the slot: the ones who get the vote.
bool IsVoter(int slot)
{
	CCSPlayerController player = Player(slot);
	return player != NULL_ENTITY && !player.IsBot();
}

// The slot's choice, if the player who made it is still the one there.
int ChoiceOf(int slot)
{
	if (g_ChoiceUser[slot] == 0 || g_ChoiceUser[slot] != Source2ModClients.GetUserId(CPlayerSlot(slot)) + 1)
		return NO_VOTE;
	return g_Choice[slot];
}

/* ============================================================================
 *   Chat
 * ========================================================================== */

void ChatTo(int slot, const char[] text)
{
	CCSPlayerController player = Player(slot);
	if (player == NULL_ENTITY || player.IsBot())
		return;
	char prefix[64], line[640];
	Source2ModTranslations.Translate("Prefix", CPlayerSlot(slot), prefix, sizeof(prefix));
	Source2ModApi.Format(line, sizeof(line), " %s%s%s %s", CHAT_GREEN, prefix, CHAT_DEFAULT, text);
	player.PrintToChat(line);
}

// Each player in their own language: %t is translated for them.
void PrintToAll(const char[] format, any ...)
{
	char text[512];
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (!IsVoter(i))
			continue;
		Source2ModTranslations.SetFormatTarget(CPlayerSlot(i));
		Source2ModApi.Format(text, sizeof(text), format, ...);
		ChatTo(i, text);
	}
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModApi.Log("%s", text);
}

void PrintTo(int slot, const char[] format, any ...)
{
	char text[512];
	Source2ModTranslations.SetFormatTarget(CPlayerSlot(slot));
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);
	ChatTo(slot, text);
}

void Reply(Source2ModCommandContext ctx, const char[] format, any ...)
{
	char text[512];
	CPlayerSlot slot = ctx.GetPlayerSlot();
	Source2ModTranslations.SetFormatTarget(slot);
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);

	CCSPlayerController player = Player(slot.Get());
	if (player == NULL_ENTITY || player.IsBot())
		Source2ModCommands.ReplyToCommand(ctx, "%s", text);
	else
		ChatTo(slot.Get(), text);
}

void CallerName(Source2ModCommandContext ctx, char[] buffer, int maxlen)
{
	CCSPlayerController player = Player(ctx.GetPlayerSlot().Get());
	if (player == NULL_ENTITY)
		Source2ModUtils.Copy(buffer, maxlen, "Console");
	else if (g_Settings.activityNames)
		player.GetPlayerName(buffer, maxlen);
	else
		Source2ModTranslations.Translate("Anonymous Admin", SOURCE2MOD_LANG_SERVER, buffer, maxlen);
}

/* ============================================================================
 *   Arguments
 *
 * Split here rather than by the engine: its tokenizer breaks at ':' as well,
 * so a SteamID target or "a: b" in a question would arrive in pieces.
 * ========================================================================== */

bool FindArg(const char[] line, int index, int &start, int &length)
{
	int pos = 0, current = 0;
	while (line[pos] != '\0')
	{
		while (line[pos] == ' ' || line[pos] == '\t')
			pos++;
		if (line[pos] == '\0')
			break;

		current++;
		bool quoted = line[pos] == '"';
		int begin = quoted ? pos + 1 : pos;
		int end = begin;
		while (line[end] != '\0' && (quoted ? line[end] != '"' : (line[end] != ' ' && line[end] != '\t')))
			end++;

		if (current == index)
		{
			start = begin;
			length = end - begin;
			return true;
		}
		pos = (quoted && line[end] == '"') ? end + 1 : end;
	}
	return false;
}

void GetArg(Source2ModCommandArgs args, int index, char[] buffer, int maxlen)
{
	char line[512];
	args.ArgS(line, sizeof(line));
	int start, length;
	buffer[0] = '\0';
	if (!FindArg(line, index, start, length))
		return;
	int n = length < maxlen - 1 ? length : maxlen - 1;
	for (int i = 0; i < n; i++)
		buffer[i] = line[start + i];
	buffer[n] = '\0';
}

// Everything after the first argument, unquoted words and all: the reason.
void GetRest(Source2ModCommandArgs args, char[] buffer, int maxlen)
{
	char line[512];
	args.ArgS(line, sizeof(line));
	int start, length;
	buffer[0] = '\0';
	if (!FindArg(line, 2, start, length))
		return;
	if (line[start - 1] == '"' && line[start + length] == '"')
	{
		// one quoted reason
		int n = length < maxlen - 1 ? length : maxlen - 1;
		for (int i = 0; i < n; i++)
			buffer[i] = line[start + i];
		buffer[n] = '\0';
		return;
	}
	Source2ModUtils.Copy(buffer, maxlen, line[start]);
}

int CountArgs(Source2ModCommandArgs args)
{
	char line[512];
	args.ArgS(line, sizeof(line));
	int start, length, n = 0;
	while (FindArg(line, n + 1, start, length))
		n++;
	return n;
}

/* ============================================================================
 *   Starting and ending a vote
 * ========================================================================== */

// Whether a vote may start now; answers the caller when it may not.
bool CanStart(Source2ModCommandContext ctx)
{
	if (g_Kind != Vote_None)
	{
		Reply(ctx, "%t", "Vote In Progress");
		return false;
	}
	int wait = RoundUp(g_LastVoteEnd + float(g_Settings.delay) - Source2ModEngine.GetEngineTime());
	if (wait > 0)
	{
		Reply(ctx, "%t", "Vote Delay", wait);
		return false;
	}
	int voters;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		if (IsVoter(i))
			voters++;
	if (voters == 0)
	{
		Reply(ctx, "%t", "No Voters");
		return false;
	}
	return true;
}

int RoundUp(float value)
{
	int whole = Source2ModMath.Float2Int(value);
	return float(whole) < value ? whole + 1 : whole;
}

// The menu for everybody, its title and options in the server's language
// (a menu is one for all; the chat lines are each player's own).
void Begin(VoteKind kind)
{
	g_Kind = kind;
	for (int i = 0; i < MAX_PLAYERS; i++)
	{
		g_Choice[i] = NO_VOTE;
		g_ChoiceUser[i] = 0;
	}

	char text[PLATFORM_MAX_PATH], label[PLATFORM_MAX_PATH + 24];
	if (HasHud() && g_Settings.hudVoteMenu)
	{
		g_HudMenu = new CustomHudMenu(g_Question);
		g_HudMenu.Position = HudMenu_Left;
		g_HudMenu.DimBackground = false;
		g_HudMenu.CaptureInput = false;
		g_HudMenu.CaptureWhenDead = true;

		if (g_YesNo)
		{
			Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, "Yes");
			Source2ModApi.Format(label, sizeof(label), "%s\nACCEPT", text);
			g_HudMenu.AddOption(label, HudMenu_Vote, 0);
			Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, "No");
			Source2ModApi.Format(label, sizeof(label), "%s\nDECLINE", text);
			g_HudMenu.AddOption(label, HudMenu_Vote, 1);
		}
		else
		{
			for (int i = 0; i < g_Answers.Length; i++)
			{
				g_Answers.GetString(i, text, sizeof(text));
				Source2ModApi.Format(label, sizeof(label), "%s\nOPTION", text);
				g_HudMenu.AddOption(label, HudMenu_Vote, i);
			}
		}

		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
			if (IsVoter(i))
				g_HudMenu.Open(CPlayerSlot(i));

		g_SecondsLeft = g_Settings.duration;
		UpdateVoteTimerAll();
		if (g_TickRunning)
			Source2ModScheduler.KillTimer(g_TickTimer);
		g_TickTimer = Source2ModScheduler.AddTimer(1.0, Timer_VoteTick, 0, TIMER_FLAG_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
		g_TickRunning = true;
	}
	else
	{
		g_Menu = new CenterHtmlMenu(g_Question);
		g_Menu.ExitButton = true;
		g_Menu.PostSelect = PostSelect_Close;
		g_Menu.Timeout = g_Settings.duration;

		if (g_YesNo)
		{
			Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, "Yes");
			g_Menu.AddMenuOption(text, Menu_Vote, 0);
			Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, "No");
			g_Menu.AddMenuOption(text, Menu_Vote, 1);
		}
		else
		{
			for (int i = 0; i < g_Answers.Length; i++)
			{
				g_Answers.GetString(i, text, sizeof(text));
				g_Menu.AddMenuOption(text, Menu_Vote, i);
			}
		}

		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
			if (IsVoter(i))
				Source2ModMenus.OpenCenterHtmlMenu(Player(i), g_Menu);
	}

	g_Timer = Source2ModScheduler.AddTimer(float(g_Settings.duration), Timer_End, 0, TIMER_FLAG_NO_MAPCHANGE);
}

int OptionCount()
{
	return g_YesNo ? 2 : g_Answers.Length;
}

void OptionText(int option, int slot, char[] buffer, int maxlen)
{
	if (g_YesNo)
		Source2ModTranslations.FormatPhrase(buffer, maxlen, slot < 0 ? SOURCE2MOD_LANG_SERVER : CPlayerSlot(slot), option == 0 ? "Yes" : "No");
	else
		g_Answers.GetString(option, buffer, maxlen);
}

void RecordVote(CCSPlayerController player, any data)
{
	int slot = player.GetSlot();
	if (slot < 0 || slot >= MAX_PLAYERS || data < 0 || data >= OptionCount())
		return;

	g_Choice[slot] = data;
	g_ChoiceUser[slot] = Source2ModClients.GetUserId(CPlayerSlot(slot)) + 1;

	char text[PLATFORM_MAX_PATH];
	OptionText(data, slot, text, sizeof(text));
	PrintTo(slot, "%t", "Voted For", text);
	if (HasHud())
	{
		if (g_Settings.hudToasts)
			CustomHud.ShowToast(CPlayerSlot(slot), HudToast_Info, "VOTE CAST", text, 2.5);
		UpdateVoteTimerAll();
	}

	// Everybody voted: no reason to wait for the timer.
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		if (IsVoter(i) && ChoiceOf(i) == NO_VOTE)
			return;
	Source2ModScheduler.NextFrame(Task_EndNow);
}

public void HudMenu_Vote(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	if (g_Kind == Vote_None || menu != g_HudMenu)
		return;
	RecordVote(player, data);
}

public void Menu_Vote(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	if (g_Kind == Vote_None || menu != g_Menu)
		return;
	RecordVote(player, data);
}

public void Task_EndNow(any data)
{
	if (g_Kind == Vote_None)
		return;
	Source2ModScheduler.KillTimer(g_Timer);
	Finish();
}

public void Timer_End(any data)
{
	if (g_Kind != Vote_None)
		Finish();
}

void EndMenu()
{
	if (g_TickRunning)
	{
		Source2ModScheduler.KillTimer(g_TickTimer);
		g_TickRunning = false;
	}
	HideVoteTimerAll();
	if (g_HudMenu != null)
	{
		delete g_HudMenu;
		g_HudMenu = null;
	}
	if (g_Menu == null)
		return;
	g_Menu.Close();
	delete g_Menu;
}

// The tally, the result in chat and what a passed vote does.
void Finish()
{
	VoteKind kind = g_Kind;
	g_Kind = Vote_None;
	g_LastVoteEnd = Source2ModEngine.GetEngineTime();
	EndMenu();

	int options = OptionCount();
	int counts[MAX_ANSWERS];
	int total;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (!IsVoter(i))
			continue;
		int choice = ChoiceOf(i);
		if (choice >= 0 && choice < options)
		{
			counts[choice]++;
			total++;
		}
	}

	if (total == 0)
	{
		PrintToAll("%t", "No Votes");
		return;
	}

	// The most votes wins; a tie goes to the first of the tied, and for a
	// Yes / No vote that is Yes -- so a tie is decided by the percentage.
	int best = 0;
	for (int i = 1; i < options; i++)
		if (counts[i] > counts[best])
			best = i;

	float share = float(counts[best]) / float(total);
	char percent[16], needed[16], text[PLATFORM_MAX_PATH];
	Source2ModApi.Format(percent, sizeof(percent), "%d", RoundUp(share * 100.0 - 0.5));

	if (kind == Vote_Custom)
	{
		OptionText(best, -1, text, sizeof(text));
		PrintToAll("%t", "Vote Result", text, percent, total);
		if (HasHud() && g_Settings.hudAnnouncements)
		{
			char sub[PLATFORM_MAX_PATH + 32];
			Source2ModApi.Format(sub, sizeof(sub), "%s (%s%% - %d votes)", text, percent, total);
			for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
				if (IsVoter(i))
					CustomHud.ShowAnnounce(CPlayerSlot(i), "VOTE RESULT", sub, 4.5, HudColor_Blue);
		}
		return;
	}

	float need = kind == Vote_Kick ? g_Settings.kickPercent : (kind == Vote_Ban ? g_Settings.banPercent : g_Settings.mapPercent);
	Source2ModApi.Format(needed, sizeof(needed), "%d", RoundUp(need * 100.0 - 0.5));
	// Yes / No: the share is that of Yes, whichever won.
	if (g_YesNo)
	{
		share = float(counts[0]) / float(total);
		Source2ModApi.Format(percent, sizeof(percent), "%d", RoundUp(share * 100.0 - 0.5));
	}
	if (share < need || (g_YesNo && counts[0] == 0))
	{
		PrintToAll("%t", "Vote Failed", percent, needed, total);
		if (HasHud() && g_Settings.hudAnnouncements)
		{
			char sub[96];
			Source2ModApi.Format(sub, sizeof(sub), "%s%% / %s%% needed (%d votes)", percent, needed, total);
			for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
				if (IsVoter(i))
					CustomHud.ShowAnnounce(CPlayerSlot(i), "VOTE FAILED", sub, 4.0, HudColor_Red);
		}
		return;
	}

	PrintToAll("%t", "Vote Passed", percent, total);
	if (HasHud() && g_Settings.hudAnnouncements)
	{
		char sub[96];
		Source2ModApi.Format(sub, sizeof(sub), "%s%% (%d votes)", percent, total);
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
			if (IsVoter(i))
				CustomHud.ShowAnnounce(CPlayerSlot(i), "VOTE PASSED", sub, 4.0, HudColor_Green);
	}
	switch (kind)
	{
		case Vote_Kick: KickTarget();
		case Vote_Ban: BanTarget();
		case Vote_Map:
		{
			// one map voted Yes / No on is answer 0; else the winner
			g_Answers.GetString(g_YesNo ? 0 : best, text, sizeof(text));
			ChangeMapSoon(text);
		}
	}
}

// The vote's target, if still on the server: its slot, else -1.
int TargetSlot()
{
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		if (Player(i) != NULL_ENTITY && Source2ModClients.GetUserId(CPlayerSlot(i)) == g_TargetUserId)
			return i;
	return -1;
}

void KickTarget()
{
	int slot = TargetSlot();
	if (slot == -1)
	{
		PrintToAll("%t", "Target Left", g_TargetName);
		return;
	}
	char reason[192];
	Source2ModTranslations.FormatPhrase(reason, sizeof(reason), CPlayerSlot(slot), "Kick Reason", g_Reason[0] != '\0' ? g_Reason : "-");
	Source2ModClients.Kick(CPlayerSlot(slot), "%s", reason);
	PrintToAll("%t", "Kicked By Vote", g_TargetName);
}

// Through the "ban" command of a bans plugin (Bans_s2m), so the ban is kept
// where every other ban is; without one, the player is kicked and the log says so.
void BanTarget()
{
	int slot = TargetSlot();
	if (slot == -1)
	{
		PrintToAll("%t", "Target Left", g_TargetName);
		return;
	}
	char reason[192];
	Source2ModTranslations.FormatPhrase(reason, sizeof(reason), SOURCE2MOD_LANG_SERVER, "Ban Reason", g_Reason[0] != '\0' ? g_Reason : "-");
	if (Source2ModCommands.Exists("ban", true))
	{
		Source2ModEngine.ServerCommand("ban #%d %d \"%s\"", g_TargetUserId, g_Settings.banMinutes, reason);
		PrintToAll("%t", "Banned By Vote", g_TargetName, g_Settings.banMinutes);
	}
	else
	{
		Source2ModApi.LogError("Vote ban of %s passed, but no \"ban\" command exists (Bans_s2m not loaded): kicked instead", g_TargetName);
		Source2ModClients.Kick(CPlayerSlot(slot), "%s", reason);
		PrintToAll("%t", "Kicked By Vote", g_TargetName);
	}
}

char g_NextMap[PLATFORM_MAX_PATH];

void ChangeMapSoon(const char[] map)
{
	Source2ModUtils.Copy(g_NextMap, sizeof(g_NextMap), map);
	PrintToAll("%t", "Changing Map", map);
	Source2ModScheduler.AddTimer(5.0, Timer_ChangeMap, 0, TIMER_FLAG_NO_MAPCHANGE);
}

public void Timer_ChangeMap(any data)
{
	Source2ModMaps.ChangeLevel(g_NextMap, "Votes: vote map");
}

/* ============================================================================
 *   Commands
 * ========================================================================== */

public void Cmd_Vote(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	int argc = CountArgs(args);
	if (argc < 1 || argc == 2 || argc > MAX_ANSWERS + 1)
	{
		Reply(ctx, "%t", "Vote Usage", MAX_ANSWERS);
		return;
	}
	if (!CanStart(ctx))
		return;

	GetArg(args, 1, g_Question, sizeof(g_Question));
	g_Answers.Clear();
	char answer[PLATFORM_MAX_PATH];
	for (int i = 2; i <= argc; i++)
	{
		GetArg(args, i, answer, sizeof(answer));
		g_Answers.PushString(answer);
	}
	g_YesNo = g_Answers.Length == 0;

	char admin[MAX_NAME_LENGTH];
	CallerName(ctx, admin, sizeof(admin));
	PrintToAll("%t", "Started Vote", admin, g_Question);
	Begin(Vote_Custom);
}

public void Cmd_VoteKick(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	StartPlayerVote(ctx, args, Vote_Kick, "VoteKick Usage", "Kick Question", "Started Kick Vote");
}

public void Cmd_VoteBan(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	StartPlayerVote(ctx, args, Vote_Ban, "VoteBan Usage", "Ban Question", "Started Ban Vote");
}

void StartPlayerVote(Source2ModCommandContext ctx, Source2ModCommandArgs args, VoteKind kind, const char[] usage,
                     const char[] question, const char[] activity)
{
	char pattern[128];
	GetArg(args, 1, pattern, sizeof(pattern));
	if (pattern[0] == '\0')
	{
		Reply(ctx, "%t", usage);
		return;
	}
	// One player: a vote is about somebody, not a group.
	int targets[1];
	char name[MAX_NAME_LENGTH];
	bool isPhrase;
	int count = Source2ModTargeting.ProcessTargetString(pattern, ctx.GetPlayerSlot(), Target_NoMulti | Target_NoBots,
	                                                    targets, 1, name, sizeof(name), isPhrase);
	if (count <= 0)
	{
		char error[128];
		Source2ModTargeting.GetTargetErrorPhrase(count, error, sizeof(error));
		Reply(ctx, "%t", error);
		return;
	}
	if (!CanStart(ctx))
		return;

	g_TargetUserId = Source2ModClients.GetUserId(CPlayerSlot(targets[0]));
	Player(targets[0]).GetPlayerName(g_TargetName, sizeof(g_TargetName));
	GetRest(args, g_Reason, sizeof(g_Reason));

	Source2ModTranslations.FormatPhrase(g_Question, sizeof(g_Question), SOURCE2MOD_LANG_SERVER, question, g_TargetName);
	g_Answers.Clear();
	g_YesNo = true;

	char admin[MAX_NAME_LENGTH];
	CallerName(ctx, admin, sizeof(admin));
	PrintToAll("%t", activity, admin, g_TargetName);
	Begin(kind);
}

public void Cmd_VoteMap(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	int argc = CountArgs(args);
	if (argc < 1 || argc > MAX_ANSWERS)
	{
		Reply(ctx, "%t", "VoteMap Usage", MAX_ANSWERS);
		return;
	}

	// Every map has to exist before the vote starts.
	ArrayList maps = new ArrayList(PLATFORM_MAX_PATH);
	char typed[PLATFORM_MAX_PATH], found[PLATFORM_MAX_PATH];
	for (int i = 1; i <= argc; i++)
	{
		GetArg(args, i, typed, sizeof(typed));
		if (Source2ModMaps.FindMap(typed, found, sizeof(found)) == FindMap_NotFound)
		{
			Reply(ctx, "%t", "Map Not Found", typed);
			delete maps;
			return;
		}
		if (maps.FindString(found) == -1)
			maps.PushString(found);
	}
	if (!CanStart(ctx))
	{
		delete maps;
		return;
	}

	g_Answers.Clear();
	for (int i = 0; i < maps.Length; i++)
	{
		maps.GetString(i, found, sizeof(found));
		g_Answers.PushString(found);
	}
	delete maps;

	char admin[MAX_NAME_LENGTH];
	CallerName(ctx, admin, sizeof(admin));
	if (g_Answers.Length == 1)
	{
		// One map: Yes / No on changing to it.
		g_Answers.GetString(0, found, sizeof(found));
		Source2ModTranslations.FormatPhrase(g_Question, sizeof(g_Question), SOURCE2MOD_LANG_SERVER, "Map Question", found);
		g_YesNo = true;
		PrintToAll("%t", "Started Map Vote", admin, found);
	}
	else
	{
		Source2ModTranslations.FormatPhrase(g_Question, sizeof(g_Question), SOURCE2MOD_LANG_SERVER, "Maps Question");
		g_YesNo = false;
		Source2ModApi.Format(typed, sizeof(typed), "%d", g_Answers.Length);
		PrintToAll("%t", "Started Maps Vote", admin, typed);
	}
	Begin(Vote_Map);
}

public void Cmd_CancelVote(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (g_Kind == Vote_None)
	{
		Reply(ctx, "%t", "No Vote Running");
		return;
	}
	Source2ModScheduler.KillTimer(g_Timer);
	g_Kind = Vote_None;
	g_LastVoteEnd = Source2ModEngine.GetEngineTime();
	EndMenu();

	char admin[MAX_NAME_LENGTH];
	CallerName(ctx, admin, sizeof(admin));
	PrintToAll("%t", "Vote Cancelled", admin);
	if (HasHud() && g_Settings.hudToasts)
	{
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
			if (IsVoter(i))
				CustomHud.ShowToast(CPlayerSlot(i), HudToast_Warning, "VOTE CANCELLED", admin, 3.5);
	}
}
