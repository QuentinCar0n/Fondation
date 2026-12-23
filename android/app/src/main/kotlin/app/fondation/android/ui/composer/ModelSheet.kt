package app.fondation.android.ui.composer

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingsStore
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.FondationSwitch
import app.fondation.android.ui.components.InfoAlert
import app.fondation.android.ui.components.LinkButton
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.components.SheetHeader
import app.fondation.android.ui.components.Symbol
import app.fondation.android.ui.components.SymbolButton
import app.fondation.android.ui.components.glass
import app.fondation.android.ui.components.pressable
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Fondation
import app.fondation.android.ui.theme.LocalMotion
import app.fondation.android.ui.theme.Type
import kotlinx.coroutines.launch
import uniffi.fondation_client_core.ModelSheet
import uniffi.fondation_client_core.ModelSheetInput
import uniffi.fondation_client_core.PhoneModel
import uniffi.fondation_client_core.effortTitle
import uniffi.fondation_client_core.limitedAccountTitle
import uniffi.fondation_client_core.permissionMode
import uniffi.fondation_client_core.phoneEffortFor
import uniffi.fondation_client_core.phoneFoldedGroups
import uniffi.fondation_client_core.phoneModelLabel
import uniffi.fondation_client_core.phoneModelSheet
import uniffi.fondation_client_core.phoneSelectValues
import uniffi.fondation_client_core.phoneStoreSelect
import uniffi.fondation_client_core.reasoningFromPrompt
import uniffi.fondation_client_core.recentModels
import uniffi.fondation_client_core.toggleFavoriteModel

/** What "Done" applies. */
data class ModelSheetResult(val model: String?, val effort: String, val mode: String)

private const val FAVORITES = "__favorites"
private const val RECENTS = "__recent"
private val RuntimeModes = listOf("supervised", "auto_accept_edits", "full_access")

/** "Thread settings": the model of the next message, its options, the catalog. Nothing moves before "Done". */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ModelSheetScreen(plan: ModelPlan, choices: MachineChoices, mode: String, defaultModel: String?, prompt: String, onRefresh: suspend () -> String?, onDone: (ModelSheetResult) -> Unit, onClose: () -> Unit) {
    val c = Fondation.colors
    val settings = LocalSettings.current
    val prefs = rememberSetting { modelPrefs() }
    val recents = rememberSetting { recentModels(state) }
    val scope = rememberCoroutineScope()
    val models = plan.models
    var picked by rememberSaveable { mutableStateOf(plan.shown) }
    var effort by rememberSaveable { mutableStateOf(plan.option?.let { phoneEffortFor(prefs.effort, it) } ?: prefs.effort) }
    var runtime by rememberSaveable { mutableStateOf(mode) }
    var input by remember { mutableStateOf(ModelSheetInput(null, "", null, false, false, false, emptyList(), emptyList(), emptyList(), false, false)) }
    var folded by rememberSaveable { mutableStateOf(phoneFoldedGroups(models, plan.shown)) }
    var alert by remember { mutableStateOf<Pair<Int, String?>?>(null) }
    var page by rememberSaveable { mutableStateOf<String?>(null) }
    var refreshing by remember { mutableStateOf(false) }
    val full = input.copy(selected = picked, favorites = prefs.favorites, hidden = prefs.hidden, recents = recents, minimal = prefs.minimal)
    val sheet = remember(models, full) { phoneModelSheet(models, full) }
    val option = models.firstOrNull { it.key == picked } ?: models.firstOrNull()
    val unavailable = stringResource(R.string.model_unavailable_detail)

    if (page != null) { ChoicePage(page!!, option, prefs, runtime, settings, { runtime = it }) { page = null }; return }

    val done = {
        val gone = picked != plan.shown && (picked in prefs.hidden || models.none { it.key == picked })
        if (gone) alert = R.string.model_unavailable to unavailable else onDone(ModelSheetResult(picked, effort, runtime))
    }
    val pick = { m: PhoneModel -> picked = m.key; effort = phoneEffortFor(effort, m) }
    val star = { m: PhoneModel -> settings.set(ComposerKeys.FAVORITES, toggleFavoriteModel(settings.text(ComposerKeys.FAVORITES), m.key)); Unit }
    val hide = { m: PhoneModel -> settings.set(ComposerKeys.HIDDEN, toggleFavoriteModel(settings.text(ComposerKeys.HIDDEN), m.key)); Unit }
    val fold = { key: String -> folded = if (key in folded) folded - key else folded + key }
    val byKey = remember(models) { models.associateBy { it.key } }

    Column(Modifier.fillMaxSize().imePadding()) {
        SheetHeader(stringResource(R.string.title_thread_settings),
            leading = { SymbolButton(Sym.Close, stringResource(R.string.cancel_thread_settings), onClose, size = 17, box = 40, tint = c.fg) },
            trailing = {
                val label = stringResource(R.string.done)
                Box(Modifier.testTag("fd.models.done").size(40.dp).pressable(done).background(c.primary, CircleShape).semantics { contentDescription = label }, Alignment.Center) { Symbol(Sym.Check, 16, tint = c.onPrimary) }
            })
        PullToRefreshBox(refreshing, { refreshing = true; scope.launch { onRefresh()?.let { alert = R.string.models_not_refreshed to it }; refreshing = false } }, Modifier.weight(1f)) {
            LazyColumn(Modifier.testTag("fd.models.list").fillMaxSize(), contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 16.dp)) {
                fun rows(prefix: String, keys: List<String>, logo: Boolean) = keys.mapNotNull(byKey::get).let { list ->
                    items(list, key = { "$prefix:${it.key}" }) { m ->
                        GroupedLine(m === list.first(), m === list.last()) {
                            ModelRow(m, m.key == (picked ?: option?.key), m.key == defaultModel, logo, m.key in prefs.favorites, m.key in prefs.hidden, input.manageHidden, choices.marks[m.instanceId], { pick(m) }, { star(m) }, { hide(m) })
                        }
                    }
                }
                if (!prefs.minimal) item("summary") { Summary(option, picked, effort, prefs.fast, choices) }
                sheet.suggested?.let { keys ->
                    keys.mapNotNull(byKey::get).let { list -> items(list, key = { "suggested:${it.key}" }) { m -> GroupedLine(m === list.first(), false) { ModelRow(m, m.key == (picked ?: option?.key), m.key == defaultModel, true, m.key in prefs.favorites, m.key in prefs.hidden, false, choices.marks[m.instanceId], { pick(m) }, { star(m) }, { hide(m) }) } } }
                    item("more") { GroupedLine(keys.isEmpty(), true) { MoreModels(input.showAll) { input = input.copy(showAll = !input.showAll) } } }
                }
                if (sheet.favorites.isNotEmpty()) {
                    item(FAVORITES) { SectionHeader(stringResource(R.string.favorites), sheet.favorites.size, FAVORITES in folded, { fold(FAVORITES) }) { Symbol(Sym.StarFilled, 14, tint = c.muted) } }
                    if (FAVORITES !in folded) rows("favorite", sheet.favorites, true)
                }
                if (sheet.recents.isNotEmpty()) {
                    item(RECENTS) { SectionHeader(stringResource(R.string.recent), sheet.recents.size, RECENTS in folded, { fold(RECENTS) }) { Symbol(Sym.Clock, 14, tint = c.muted) } }
                    if (RECENTS !in folded) rows("recent", sheet.recents, true)
                }
                sheet.empty?.let { item("empty") { Box(Modifier.fillMaxWidth().padding(vertical = 40.dp), Alignment.Center) { Text(it, style = Type.scaled(14), color = c.muted) } } }
                sheet.sections.forEach { section ->
                    item("group:${section.group}") {
                        val first = models.first { it.group == section.group }
                        val mark = choices.marks[first.instanceId]
                        val until = choices.accounts.firstOrNull { it.instanceId == first.instanceId }?.limitedUntilMs?.takeIf { it > System.currentTimeMillis() }
                        SectionHeader(until?.let { limitedAccountTitle(section.group, exactTime(it)) } ?: section.group, section.keys.size, section.group in folded, { fold(section.group) }, spoken = section.group, design = mark) { AccountLogo(first.provider, mark, 18) }
                    }
                    if (section.group !in folded) rows("model", section.keys, false)
                }
                if (option?.chatgptSharing == true) item("sharing") { SharingRow(option.authEmail) { alert = R.string.chatgpt_sharing_on to it } }
                if (prefs.advanced) options(option, effort, { effort = it }, prefs, settings, runtime, reasoningFromPrompt(prompt, option?.provider), { page = it }) { alert = R.string.reasoning_by_prompt to null }
                if (!prefs.minimal) {
                    item("catalog") { OptionsTitle(stringResource(R.string.catalog)) }
                    item("manage") { GroupedLine(true, true) { SwitchLine(stringResource(R.string.manage_hidden_models), input.manageHidden) { input = input.copy(manageHidden = it) } } }
                }
            }
        }
        BottomBar(input, sheet) { input = it }
    }
    alert?.let { (title, text) -> InfoAlert(stringResource(title), text ?: stringResource(R.string.reasoning_by_prompt_detail)) { alert = null } }
}

private fun LazyListScope.options(
    option: PhoneModel?, effort: String, onEffort: (String) -> Unit, prefs: ModelPrefs, settings: SettingsStore, runtime: String, locked: Boolean, onPage: (String) -> Unit, onLocked: () -> Unit,
) {
    item("options") { OptionsTitle(stringResource(R.string.options)) }
    val agents = option?.agents.orEmpty()
    val lines = buildList<Pair<String, @Composable () -> Unit>> {
        add("reasoning" to { if (locked) ValueLine(stringResource(R.string.reasoning), effortTitle(effort), onLocked) else EffortChips(option, effort, onEffort) })
        if (option?.supportsThinking == true) add("thinking" to { SwitchLine(stringResource(R.string.thinking), prefs.thinking) { settings.set(ComposerKeys.THINKING, it) } })
        if (option?.supportsFast == true) add("fast" to { SwitchLine(stringResource(R.string.fast_mode), prefs.fast) { settings.set(ComposerKeys.FAST, it) } })
        if (agents.isNotEmpty()) add("agent" to { ValueLine(stringResource(R.string.agent), (prefs.agent.takeIf { it in agents } ?: agents[0]).replaceFirstChar(Char::uppercase)) { onPage("agent") } })
        option?.selects?.forEach { s -> add("select:${s.id}" to { ValueLine(s.title, phoneSelectValues(listOf(s), prefs.selects)[s.id].let { v -> s.choices.firstOrNull { it.id == v }?.label.orEmpty() }) { onPage("select:${s.id}") } }) }
        if (!prefs.minimal) add("runtime" to { ValueLine(stringResource(R.string.runtime), permissionMode(runtime).title) { onPage("runtime") } })
    }
    items(lines, key = { "option:${it.first}" }) { line -> GroupedLine(line === lines.first(), line === lines.last()) { line.second() } }
}

private fun shape(first: Boolean, last: Boolean): Shape = RoundedCornerShape(if (first) 19.dp else 0.dp, if (first) 19.dp else 0.dp, if (last) 19.dp else 0.dp, if (last) 19.dp else 0.dp)

@Composable
private fun GroupedLine(first: Boolean, last: Boolean, content: @Composable () -> Unit) {
    val c = Fondation.colors
    Column(Modifier.fillMaxWidth().clip(shape(first, last)).background(c.groupedCard)) {
        Box(Modifier.padding(horizontal = 16.dp)) { content() }
        if (!last) HorizontalDivider(Modifier.padding(start = 16.dp), 0.5.dp, c.border)
    }
}

@Composable
private fun Summary(option: PhoneModel?, picked: String?, effort: String, fast: Boolean, choices: MachineChoices) {
    val c = Fondation.colors
    val name = option?.shortLabel ?: picked?.let { phoneModelLabel(it) } ?: stringResource(R.string.choose_model)
    val detail = listOfNotNull(option?.group, effortTitle(effort), if (option?.supportsFast == true && fast) stringResource(R.string.fast) else null).joinToString(" · ")
    val spoken = stringResource(R.string.selected_model, option?.label ?: name, option?.group.orEmpty(), effortTitle(effort))
    Row(
        Modifier.padding(vertical = 4.dp).fillMaxWidth().glass(RoundedCornerShape(18.dp)).semantics(mergeDescendants = true) { contentDescription = spoken }.padding(horizontal = 14.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
        Box(Modifier.size(34.dp), Alignment.Center) { AccountLogo(option?.provider ?: "Claude", option?.instanceId?.let(choices.marks::get), 26) }
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(name, style = Type.scaled(17, FontWeight.SemiBold), color = c.fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(detail, style = Type.scaled(13), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
private fun SectionHeader(title: String, count: Int, folded: Boolean, onFold: () -> Unit, spoken: String = title, design: AccountMark? = null, icon: @Composable () -> Unit) {
    val c = Fondation.colors
    val label = pluralStringResource(R.plurals.group_models, count, spoken, count)
    val turn by animateFloatAsState(if (folded) -90f else 0f, LocalMotion.current.snappy(), label = "fold")
    Row(
        Modifier.fillMaxWidth().padding(top = 12.dp).heightIn(min = 44.dp).pressable(onFold, pressedScale = 1f).semantics(mergeDescendants = true) { contentDescription = label; heading() }.padding(horizontal = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        icon()
        Text(title, Modifier.weight(1f), style = Type.scaled(15, if (design?.bold == true) FontWeight.Bold else FontWeight.Normal, design?.fontDesign ?: app.fondation.android.ui.theme.FontDesign.Default), color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Symbol(Sym.ExpandDown, 12, Modifier.rotate(turn), c.muted)
    }
}

@Composable
private fun ModelRow(
    m: PhoneModel, on: Boolean, default: Boolean, logo: Boolean, starred: Boolean, hidden: Boolean, manage: Boolean, mark: AccountMark?, onPick: () -> Unit, onStar: () -> Unit, onHide: () -> Unit,
) {
    val c = Fondation.colors
    Row(Modifier.fillMaxWidth().heightIn(min = 52.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.weight(1f).testTag("fd.model.${m.key}").heightIn(min = 52.dp).pressable(onPick, pressedScale = 1f).semantics(mergeDescendants = true) { contentDescription = m.label; selected = on }, Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            if (logo) AccountLogo(m.provider, mark, 18)
            Column(Modifier.weight(1f, fill = false)) {
                Text(m.label, style = Type.scaled(17), color = c.fg, maxLines = 2, overflow = TextOverflow.Ellipsis)
                m.upstream?.let { Text(it, style = Type.scaled(13), color = c.muted, maxLines = 1) }
            }
            if (hidden) Text(stringResource(R.string.hidden), style = Type.scaled(12), color = c.muted)
            if (m.unavailable) Text(stringResource(R.string.unavailable), style = Type.scaled(12), color = c.muted)
            if (default) Text(stringResource(R.string.default_badge), Modifier.background(c.chip, RoundedCornerShape(6.dp)).padding(horizontal = 6.dp, vertical = 2.dp), style = Type.scaled(12, FontWeight.SemiBold), color = c.muted)
            if (on) Symbol(Sym.Check, 15, tint = c.primary)
        }
        if (manage) SymbolButton(if (hidden) Sym.EyeOff else Sym.Eye, stringResource(if (hidden) R.string.show_model else R.string.hide_model, m.provider, m.label), onHide, size = 17, box = 40, tint = c.muted)
        SymbolButton(if (starred) Sym.StarFilled else Sym.Star, stringResource(if (starred) R.string.remove_favorite else R.string.add_favorite, m.provider, m.label), onStar, size = 17, box = 40, tint = if (starred) c.warning else c.muted)
    }
}

@Composable
private fun MoreModels(open: Boolean, onToggle: () -> Unit) {
    val c = Fondation.colors
    val turn by animateFloatAsState(if (open) 180f else 0f, LocalMotion.current.snappy(), label = "more")
    Row(Modifier.testTag("fd.models.more").fillMaxWidth().heightIn(min = 52.dp).pressable(onToggle, pressedScale = 1f), Arrangement.SpaceBetween, Alignment.CenterVertically) {
        Text(stringResource(if (open) R.string.fewer_models else R.string.more_models), style = Type.scaled(17), color = c.fg)
        Symbol(Sym.ExpandDown, 13, Modifier.rotate(turn), c.muted)
    }
}

@Composable
private fun OptionsTitle(text: String) = Text(text, Modifier.padding(start = 4.dp, top = 20.dp, bottom = 6.dp).semantics { heading() }, style = Type.scaled(15), color = Fondation.colors.muted)

@Composable
private fun EffortChips(option: PhoneModel?, effort: String, onPick: (String) -> Unit) {
    val c = Fondation.colors
    Column(Modifier.padding(vertical = 10.dp), Arrangement.spacedBy(8.dp)) {
        Text(stringResource(R.string.reasoning), style = Type.scaled(15), color = c.fg)
        Row(Modifier.horizontalScroll(rememberScrollState()), Arrangement.spacedBy(6.dp)) {
            (option?.efforts ?: uniffi.fondation_client_core.effortLevels()).forEach { e ->
                val on = e == effort
                val spoken = if (e == option?.defaultEffort) stringResource(R.string.named_default, effortTitle(e)) else effortTitle(e)
                Box(Modifier.heightIn(min = 44.dp).pressable({ onPick(e) }).semantics(mergeDescendants = true) { contentDescription = spoken; selected = on }, Alignment.Center) {
                    Text(
                        if (e == "xhigh") stringResource(R.string.effort_xhigh) else effortTitle(e), Modifier.background(if (on) c.primary else c.fg.copy(alpha = 0.08f), CircleShape).padding(horizontal = 12.dp, vertical = 7.dp),
                        style = Type.scaled(14, if (on) FontWeight.SemiBold else FontWeight.Normal), color = if (on) c.onPrimary else c.fg,
                    )
                }
            }
        }
    }
}

@Composable
private fun SwitchLine(title: String, on: Boolean, onChange: (Boolean) -> Unit) = Row(
    Modifier.fillMaxWidth().heightIn(min = 52.dp).pressable({ onChange(!on) }, pressedScale = 1f, role = androidx.compose.ui.semantics.Role.Switch).semantics(mergeDescendants = true) { }, Arrangement.SpaceBetween, Alignment.CenterVertically,
) { Text(title, Modifier.weight(1f), style = Type.scaled(17), color = Fondation.colors.fg); FondationSwitch(on, onChange) }

@Composable
private fun ValueLine(title: String, value: String, onOpen: () -> Unit) = Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).pressable(onOpen, pressedScale = 1f), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    val c = Fondation.colors
    Text(title, Modifier.weight(1f), style = Type.scaled(17), color = c.fg)
    Text(value, style = Type.scaled(16), color = c.muted)
    Symbol(Sym.Forward, 13, tint = c.chevron)
}

/** A page of choices: a check on the value; a pick goes back. */
@Composable
private fun ChoicePage(page: String, option: PhoneModel?, prefs: ModelPrefs, runtime: String, settings: SettingsStore, onRuntime: (String) -> Unit, onBack: () -> Unit) {
    val c = Fondation.colors
    BackHandler(onBack = onBack)
    val select = option?.selects?.firstOrNull { page == "select:${it.id}" }
    val agents = option?.agents.orEmpty()
    val title = select?.title ?: stringResource(if (page == "agent") R.string.agent else R.string.runtime)
    val rows: List<Pair<String, String>> = select?.choices?.map { it.id to it.label } ?: if (page == "agent") agents.map { it to it.replaceFirstChar(Char::uppercase) } else RuntimeModes.map { it to permissionMode(it).title }
    val now = when { select != null -> phoneSelectValues(listOf(select), prefs.selects)[select.id]; page == "agent" -> prefs.agent.takeIf { it in agents } ?: agents.firstOrNull(); else -> runtime }
    Column(Modifier.fillMaxSize()) {
        SheetHeader(title, leading = { SymbolButton(Sym.Back, stringResource(R.string.back), onBack, size = 17, box = 40, tint = c.fg) })
        Column(Modifier.padding(16.dp)) {
            rows.forEachIndexed { i, (id, label) ->
                GroupedLine(i == 0, i == rows.lastIndex) {
                    Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).pressable({
                        when { select != null -> settings.set(ComposerKeys.SELECTS, phoneStoreSelect(prefs.selects, select.id, id)); page == "agent" -> settings.set(ComposerKeys.AGENT, id); else -> onRuntime(id) }
                        onBack()
                    }, pressedScale = 1f).semantics(mergeDescendants = true) { selected = id == now }, verticalAlignment = Alignment.CenterVertically) {
                        Text(label, Modifier.weight(1f), style = Type.scaled(17), color = c.fg)
                        if (id == now) Symbol(Sym.Check, 16, tint = c.primary)
                    }
                }
            }
        }
    }
}

@Composable
private fun BottomBar(input: ModelSheetInput, sheet: ModelSheet, onInput: (ModelSheetInput) -> Unit) {
    val c = Fondation.colors
    var open by remember { mutableStateOf(false) }
    val filtered = input.favoritesOnly || input.group != null || input.showLegacy
    Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
        Box {
            RoundBarButton(Sym.FilterLines, stringResource(R.string.model_filters), { open = true }, Modifier.testTag("fd.models.filter").size(48.dp), size = 19, selected = filtered)
            DropdownMenu(open, { open = false }, containerColor = c.popover) {
                val entry: @Composable (String, Boolean, () -> Unit) -> Unit = { text, on, run ->
                    DropdownMenuItem({ Text(text, style = Type.dynamic(16), color = c.fg) }, { open = false; run() }, Modifier.semantics { selected = on }, leadingIcon = { Box(Modifier.size(20.dp), Alignment.Center) { if (on) Symbol(Sym.Check, 16, tint = c.fg) } })
                }
                entry(stringResource(R.string.favorites_only), input.favoritesOnly) { onInput(input.copy(favoritesOnly = !input.favoritesOnly)) }
                HorizontalDivider(color = c.border)
                Text(stringResource(R.string.provider), Modifier.padding(horizontal = 12.dp, vertical = 6.dp), style = Type.dynamic(13), color = c.muted)
                entry(stringResource(R.string.all_providers), input.group == null) { onInput(input.copy(group = null)) }
                sheet.groups.forEach { g -> entry(g, input.group == g) { onInput(input.copy(group = g)) } }
                if (sheet.hasLegacy) { HorizontalDivider(color = c.border); entry(stringResource(R.string.show_legacy_models), input.showLegacy) { onInput(input.copy(showLegacy = !input.showLegacy)) } }
            }
        }
        SearchField(input.query, { onInput(input.copy(query = it)) }, stringResource(R.string.find_a_model), Modifier.weight(1f).testTag("fd.models.search"))
    }
}

/** The account shares a ChatGPT plan with this app. Its address shows in the alert only. */
@Composable
private fun SharingRow(email: String?, onTell: (String) -> Unit) {
    val c = Fondation.colors
    val context = LocalContext.current
    val spoken = stringResource(R.string.chatgpt_sharing_active)
    val text = listOfNotNull(email, stringResource(R.string.chatgpt_sharing_1), stringResource(R.string.chatgpt_sharing_2)).joinToString("\n\n")
    val failed = stringResource(R.string.chatgpt_not_opened)
    Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
        Row(Modifier.heightIn(min = 44.dp).pressable({ onTell(text) }).semantics(mergeDescendants = true) { contentDescription = spoken }, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            ProviderLogo("codex", 14)
            Text(stringResource(R.string.using_chatgpt_plan), style = Type.scaled(12), color = c.muted)
        }
        LinkButton(stringResource(R.string.manage_usage), { if (!openChatGpt(context)) onTell(failed) }, size = 12, weight = FontWeight.Medium)
    }
}
