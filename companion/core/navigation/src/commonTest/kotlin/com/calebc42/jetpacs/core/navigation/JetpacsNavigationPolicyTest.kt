package com.calebc42.jetpacs.core.navigation

import kotlin.test.Test
import kotlin.test.assertEquals

class JetpacsNavigationPolicyTest {
    private val pairing = "pairing-1"
    private val catalog = JetpacsNavKey.Catalog(pairing)
    private val surface = JetpacsNavKey.Surface(pairing, "app:files")

    @Test
    fun requiredOnboardingOwnsTheOnlyDestination() {
        assertEquals(
            listOf(JetpacsNavKey.Pairing),
            reconcileJetpacsBackStack(
                listOf(catalog, surface, JetpacsNavKey.Settings),
                pairing,
                setOf("app:files"),
                onboardingRequired = true,
            ),
        )
    }

    @Test
    fun removedSurfacePopsWithoutSynthesizingAnotherDestination() {
        assertEquals(
            listOf(catalog),
            reconcileJetpacsBackStack(
                listOf(catalog, surface),
                pairing,
                emptySet(),
                onboardingRequired = false,
            ),
        )
    }

    @Test
    fun hiddenSurfaceUpdatesDoNotChangeTheSelectedRoute() {
        assertEquals(
            listOf(catalog, surface),
            reconcileJetpacsBackStack(
                listOf(catalog, surface),
                pairing,
                setOf("app:files", "app:glasspane"),
                onboardingRequired = false,
            ),
        )
    }

    @Test
    fun restoredLeafGetsAReceiverOwnedCatalogRoot() {
        assertEquals(
            listOf(catalog, surface),
            reconcileJetpacsBackStack(
                listOf(surface),
                pairing,
                setOf("app:files"),
                onboardingRequired = false,
            ),
        )
    }

    @Test
    fun completedOnboardingCannotRemainTheRestoredRoot() {
        assertEquals(
            listOf(catalog, JetpacsNavKey.Pairing),
            reconcileJetpacsBackStack(
                listOf(JetpacsNavKey.Pairing),
                pairing,
                setOf("app:files"),
                onboardingRequired = false,
            ),
        )
    }

    @Test
    fun catalogIsCanonicalizedToOneReceiverRoot() {
        assertEquals(
            listOf(catalog, surface),
            reconcileJetpacsBackStack(
                listOf(catalog, surface, catalog),
                pairing,
                setOf("app:files"),
                onboardingRequired = false,
            ),
        )
    }

    @Test
    fun keysFromAnotherPairingAreDiscarded() {
        assertEquals(
            listOf(catalog),
            reconcileJetpacsBackStack(
                listOf(
                    JetpacsNavKey.Catalog("pairing-2"),
                    JetpacsNavKey.Surface("pairing-2", "app:files"),
                ),
                pairing,
                setOf("app:files"),
                onboardingRequired = false,
            ),
        )
    }

    @Test
    fun duplicateNavigationRequestDoesNotGrowTheStack() {
        assertEquals(
            listOf(catalog, JetpacsNavKey.Settings),
            pushJetpacsDestination(
                listOf(catalog, JetpacsNavKey.Settings),
                JetpacsNavKey.Settings,
            ),
        )
    }

    @Test
    fun returningToEarlierDestinationUnwindsInsteadOfStackingDuplicates() {
        val glasspane = JetpacsNavKey.Surface(pairing, "app:glasspane")
        assertEquals(
            listOf(catalog, glasspane),
            pushJetpacsDestination(
                listOf(catalog, glasspane, surface),
                glasspane,
            ),
        )
    }

    @Test
    fun reconcileDeduplicatesNonAdjacentSurfaces() {
        val glasspane = JetpacsNavKey.Surface(pairing, "app:glasspane")
        assertEquals(
            listOf(catalog, glasspane, surface),
            reconcileJetpacsBackStack(
                listOf(catalog, glasspane, surface, glasspane),
                pairing,
                setOf("app:files", "app:glasspane"),
                onboardingRequired = false,
            ),
        )
    }

    @Test
    fun surfaceOpenPushesAPresentAppSurface() {
        val apps = JetpacsNavKey.Surface(pairing, "app:jetpacs.app-store")
        assertEquals(
            listOf(catalog, surface, apps),
            openPresentJetpacsSurface(
                listOf(catalog, surface),
                pairing,
                setOf("app:files", "app:jetpacs.app-store"),
                "app:jetpacs.app-store",
            ),
        )
    }

    @Test
    fun surfaceOpenIsANoOpForAnAbsentTarget() {
        assertEquals(
            listOf(catalog, surface),
            openPresentJetpacsSurface(
                listOf(catalog, surface),
                pairing,
                setOf("app:files"),
                "app:jetpacs.app-store",
            ),
        )
    }

    @Test
    fun surfaceOpenNeverSelectsANonAppDestination() {
        assertEquals(
            listOf(catalog, surface),
            openPresentJetpacsSurface(
                listOf(catalog, surface),
                pairing,
                setOf("notification:wrong"),
                "notification:wrong",
            ),
        )
    }

    @Test
    fun configuredDefaultAppSurfaceOwnsTheRootAndFallsBackToHubWhenAbsent() {
        val hub = JetpacsNavKey.Surface(pairing, "app:hub")
        val glasspane = JetpacsNavKey.Surface(pairing, "app:glasspane")
        val apps = JetpacsNavKey.Surface(pairing, "app:jetpacs.app-store")

        // When the configured default app is present, it is the launch root.
        assertEquals(
            listOf(glasspane),
            reconcileJetpacsBackStack(
                listOf(glasspane),
                pairing,
                setOf("app:hub", "app:glasspane"),
                onboardingRequired = false,
                defaultAppSurface = "app:glasspane",
            ),
        )

        // Navigating to Apps keeps Glasspane as the sole root underneath.
        assertEquals(
            listOf(glasspane, apps),
            reconcileJetpacsBackStack(
                listOf(apps),
                pairing,
                setOf("app:hub", "app:glasspane", "app:jetpacs.app-store"),
                onboardingRequired = false,
                defaultAppSurface = "app:glasspane",
            ),
        )

        // If the default app is disabled or removed, fallback to `app:hub` is automatic.
        assertEquals(
            listOf(hub),
            reconcileJetpacsBackStack(
                listOf(glasspane),
                pairing,
                setOf("app:hub"),
                onboardingRequired = false,
                defaultAppSurface = "app:glasspane",
            ),
        )
    }
}
