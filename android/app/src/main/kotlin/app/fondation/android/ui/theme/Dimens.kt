package app.fondation.android.ui.theme

import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.unit.dp

/** Corner radii. A card is concentric with a 30 dp app icon placed 11 dp from its edge. */
object Radii {
    val card = 19.dp
    val inner = 8.dp
    val dataCard = 16.dp
    val dataInset = 10.dp
    val banner = 12.dp
    val palette = 20.dp
    val toast = 24.dp
    val composer = 26.dp
    val row = 10.dp
    val chip = 6.dp
}

object Shapes {
    val card = RoundedCornerShape(Radii.card)
    val inner = RoundedCornerShape(Radii.inner)
    val dataCard = RoundedCornerShape(Radii.dataCard)
    val dataInset = RoundedCornerShape(Radii.dataInset)
    val banner = RoundedCornerShape(Radii.banner)
    val palette = RoundedCornerShape(Radii.palette)
    val toast = RoundedCornerShape(Radii.toast)
    val row = RoundedCornerShape(Radii.row)
    val chip = RoundedCornerShape(Radii.chip)
    val project = RoundedCornerShape(24.dp)
    val capsule = CircleShape
}

/** Spacing and sizes (FMetrics and DataMetrics of iOS). */
object Dimens {
    val rowMinHeight = 44.dp
    val rowPadding = 11.dp
    val pagePadding = 16.dp
    /** Between two groups of rows. */
    val groupGap = 20.dp
    /** Between the title of a group and the group. */
    val headerGap = 6.dp
    val pillHeight = 22.dp
    /** Smallest visual size of a control. Compose extends the touch target to 48 dp around it. */
    val target = 44.dp
    val roundButton = 44.dp
    val dataCardPadding = 16.dp
    val dataGrid = 12.dp
    val dataSection = 28.dp
    /** A data page grows to this width, then centers. */
    val dataMaxWidth = 1040.dp
    /** The new chat screen on a tablet. */
    val homeMaxWidth = 720.dp
    val timelineGap = 22.dp
    val replyActionsGap = 12.dp
    val hairline = 0.5.dp

    val sidebarMin = 280.dp
    val sidebar = 320.dp
    val sidebarMax = 420.dp
    /** From this window width the sidebar button maximizes the content. */
    val wideWindow = 1100.dp
    val inspectorMin = 300.dp
    val inspectorMax = 720.dp
}
