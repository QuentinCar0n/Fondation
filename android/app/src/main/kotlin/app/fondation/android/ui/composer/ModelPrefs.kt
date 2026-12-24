package app.fondation.android.ui.composer

import app.fondation.android.data.SettingsStore
import uniffi.fondation_client_core.ComposerPick
import uniffi.fondation_client_core.ComposerSwitches
import uniffi.fondation_client_core.PhoneModel
import uniffi.fondation_client_core.SendTarget
import uniffi.fondation_client_core.ThreadView
import uniffi.fondation_client_core.TurnOptions
import uniffi.fondation_client_core.favoriteModels
import uniffi.fondation_client_core.isAdvancedMode
import uniffi.fondation_client_core.mobileSendTarget
import uniffi.fondation_client_core.mobileShownModel
import uniffi.fondation_client_core.mobileTurnOptions
import uniffi.fondation_client_core.phoneModelsWith
import uniffi.fondation_client_core.phoneSelectValues

object ComposerKeys {
    const val MODEL = "fondation.mobile.model"
    const val EFFORT = "fondation.mobile.effort"
    const val THINKING = "fondation.mobile.thinking"
    const val FAST = "fondation.mobile.fastMode"
    const val AGENT = "fondation.mobile.agent"
    const val SELECTS = "fondation.mobile.modelSelects"
    const val FAVORITES = "fondation.mobile.favoriteModels"
    const val HIDDEN = "fondation.mobile.hiddenModels"
    const val PICKER = "fondation.mobile.modelPicker"
    const val CHIP_LABEL = "fondation.mobile.modelChipLabel"
    const val ENTER_SENDS = "fondation.mobile.enterSends"
    const val SKILLS_IN_SLASH = "pref.chat.showSkillsInSlashMenu"
}

/** The choices of the user for the models, as the settings hold them now. */
data class ModelPrefs(
    val model: String = "", val effort: String = "medium", val thinking: Boolean = true, val fast: Boolean = false, val agent: String = "", val selects: String = "",
    val favorites: List<String> = emptyList(), val hidden: List<String> = emptyList(), val picker: String = "full", val chipLabel: String = "", val advanced: Boolean = false,
) {
    /** One short list instead of every account. */
    val minimal: Boolean get() = !advanced || picker == "minimal"
}

fun SettingsStore.modelPrefs() = ModelPrefs(
    text(ComposerKeys.MODEL), text(ComposerKeys.EFFORT).ifEmpty { "medium" }, bool(ComposerKeys.THINKING), bool(ComposerKeys.FAST), text(ComposerKeys.AGENT), text(ComposerKeys.SELECTS),
    favoriteModels(text(ComposerKeys.FAVORITES)), favoriteModels(text(ComposerKeys.HIDDEN)), text(ComposerKeys.PICKER), text(ComposerKeys.CHIP_LABEL), isAdvancedMode(state),
)

/** The model a composer shows, and what a message takes with it. */
data class ModelPlan(val shown: String?, val option: PhoneModel?, val models: List<PhoneModel>, val target: SendTarget, val options: TurnOptions)

fun modelPlan(choices: MachineChoices, prefs: ModelPrefs, thread: ThreadView?, threadId: String?, picked: Boolean, projectProvider: String?): ModelPlan {
    val pick = ComposerPick(threadId, thread?.providerInstanceId, thread?.modelId, prefs.model, if (picked) threadId ?: "draft" else null, projectProvider)
    val shown = mobileShownModel(pick, choices.providers)
    val models = phoneModelsWith(choices.models, shown, choices.providers.firstOrNull { it.instanceId == thread?.providerInstanceId }?.let { if (it.label == "Claude Code") "Claude" else it.label })
    val option = models.firstOrNull { it.key == shown }
    val options = mobileTurnOptions(ComposerSwitches(prefs.effort, prefs.thinking, prefs.fast, prefs.agent, shown, option?.provider, option?.supportsFast == true, option?.agents.orEmpty()))
    val selects = option?.selects.orEmpty().let { if (it.isEmpty()) null else phoneSelectValues(it, prefs.selects) }
    return ModelPlan(shown, option, models, mobileSendTarget(pick, choices.providers), options.copy(selects = selects))
}
