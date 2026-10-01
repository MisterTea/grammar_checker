package com.mistertea.grammarchecker

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.mistertea.grammarchecker.ui.theme.GrammarCheckerTheme

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            GrammarCheckerTheme {
                GrammarCheckerApp()
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GrammarCheckerApp(
    checkerProviders: List<(Context) -> GrammarCheckerEngine> = listOf(
        { context -> GrammarCheckerEngines.create(context) }
    )
) {
    Scaffold(
        topBar = { TopAppBar(title = { Text("Grammar Checker") }) },
        modifier = Modifier.fillMaxSize()
    ) { innerPadding ->
        GrammarCheckerScreen(
            innerPadding = innerPadding,
            checkerProviders = checkerProviders
        )
    }
}

@Composable
fun GrammarCheckerScreen(
    innerPadding: PaddingValues,
    checkerProviders: List<(Context) -> GrammarCheckerEngine>
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val model = remember {
        CheckerScreenModel(checkerProviders.map { provider -> provider(context) }, scope)
    }
    val state by model.state.collectAsState()
    val scrollState = rememberScrollState()
    var inputText by rememberSaveable { mutableStateOf("") }

    DisposableEffect(Unit) {
        onDispose { model.close() }
    }

    LaunchedEffect(Unit) { model.initialize() }

    Column(
        modifier = Modifier
            .padding(innerPadding)
            .padding(16.dp)
            .fillMaxSize()
            .verticalScroll(scrollState),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Text(
            text = "${state.statusText} (Engine: ${state.engineLabel})",
            modifier = Modifier.testTag("statusText")
        )
        Button(
            onClick = {
                context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            },
            modifier = Modifier.fillMaxWidth()
        ) {
            Text("Open Accessibility Settings")
        }
        Text(
            text = "Enable \"Grammar Suggestions Overlay\" to check text in other apps.",
            modifier = Modifier.fillMaxWidth()
        )
        var debugOverlay by remember { mutableStateOf(OverlaySettings.isDebug(context)) }
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.weight(1f)) {
                Text("Debug overlay")
                Text(
                    text = "Show each check's status and one suggestion at a time.",
                    style = MaterialTheme.typography.bodySmall
                )
            }
            Switch(
                checked = debugOverlay,
                onCheckedChange = {
                    debugOverlay = it
                    OverlaySettings.setDebug(context, it)
                },
                modifier = Modifier.testTag("debugOverlaySwitch")
            )
        }
        state.errorText?.let { errorText ->
            Text(text = errorText, modifier = Modifier.fillMaxWidth().testTag("errorText"))
        }
        OutlinedTextField(
            value = inputText,
            onValueChange = { inputText = it },
            label = { Text("Enter text to check") },
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 160.dp)
                .testTag("inputText"),
            keyboardOptions = KeyboardOptions.Default.copy(imeAction = ImeAction.Default)
        )
        Button(
            onClick = { model.check(inputText) },
            enabled = inputText.isNotBlank() && !state.isWorking,
            modifier = Modifier.testTag("checkButton")
        ) {
            if (state.isWorking) {
                CircularProgressIndicator(modifier = Modifier.heightIn(max = 20.dp))
                Text(text = " Checking...")
            } else {
                Text("Check Grammar")
            }
        }
        if (state.outputText.isNotBlank()) {
            Text(text = "Corrected:")
            OutlinedTextField(
                value = state.outputText,
                onValueChange = {},
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 140.dp)
                    .testTag("outputText"),
                readOnly = true
            )
        }
    }
}

@Preview(showBackground = true)
@Composable
fun GrammarCheckerPreview() {
    GrammarCheckerTheme {
        GrammarCheckerApp()
    }
}
