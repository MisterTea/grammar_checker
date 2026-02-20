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
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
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
        { context -> MediaPipeGrammarChecker(context) }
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
    val checkers = remember { checkerProviders.map { provider -> provider(context) } }
    val scope = rememberCoroutineScope()
    val scrollState = rememberScrollState()

    var inputText by rememberSaveable { mutableStateOf("") }
    var outputText by rememberSaveable { mutableStateOf("") }
    var isWorking by rememberSaveable { mutableStateOf(false) }
    var statusText by rememberSaveable { mutableStateOf("Model not loaded") }
    var errorText by rememberSaveable { mutableStateOf<String?>(null) }
    var activeChecker by remember { mutableStateOf<GrammarCheckerEngine?>(null) }
    var engineLabel by rememberSaveable { mutableStateOf("None") }

    DisposableEffect(Unit) {
        onDispose {
            checkers.forEach { checker -> checker.close() }
        }
    }

    LaunchedEffect(Unit) {
        statusText = "Preparing model..."
        errorText = null
        val errors = mutableListOf<String>()
        var loaded = false
        for ((index, checker) in checkers.withIndex()) {
            val result = withContext(Dispatchers.IO) { checker.initIfNeeded() }
            if (result.isSuccess) {
                activeChecker = checker
                engineLabel = checker.name
                statusText = if (index == 0) "Model ready" else "Using fallback model"
                if (errors.isNotEmpty()) {
                    errorText = errors.joinToString(separator = "\n")
                }
                loaded = true
                break
            } else {
                val message = result.exceptionOrNull()?.message ?: "Unknown error"
                errors.add("${checker.name}: $message")
            }
        }
        if (!loaded) {
            statusText = "Model error"
            errorText = errors.joinToString(separator = "\n")
        }
    }

    Column(
        modifier = Modifier
            .padding(innerPadding)
            .padding(16.dp)
            .fillMaxSize()
            .verticalScroll(scrollState),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Text(text = "$statusText (Engine: $engineLabel)")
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
        if (errorText != null) {
            Text(text = errorText ?: "", modifier = Modifier.fillMaxWidth())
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
            onClick = {
                val checker = activeChecker
                if (inputText.isBlank() || isWorking || checker == null) return@Button
                isWorking = true
                errorText = null
                outputText = ""
                scope.launch {
                    val result = withContext(Dispatchers.IO) {
                        checker.checkGrammar(inputText)
                    }
                    if (result.isSuccess) {
                        outputText = result.getOrDefault("")
                    } else {
                        errorText = result.exceptionOrNull()?.message
                    }
                    isWorking = false
                }
            },
            enabled = inputText.isNotBlank() && !isWorking
            ,
            modifier = Modifier.testTag("checkButton")
        ) {
            if (isWorking) {
                CircularProgressIndicator(modifier = Modifier.heightIn(max = 20.dp))
                Text(text = " Checking...")
            } else {
                Text("Check Grammar")
            }
        }
        if (outputText.isNotBlank()) {
            Text(text = "Corrected:")
            OutlinedTextField(
                value = outputText,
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
